import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rove/app.dart';
import 'package:rove/core/controller.dart';
import 'package:rove/core/projection.dart';
import 'package:rove/core/transport.dart';
import 'package:rove/features/live/rich_content.dart';
import 'package:rove/features/live/connection.dart';
import 'package:rove/design/theme.dart';

void main() {
  testWidgets(
    'connection form remains reachable at mobile width and large text',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: RoveTheme.build(Brightness.light),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: ConnectionPage(onToggleTheme: () {}),
        ),
      );
      await tester.ensureVisible(find.text('手动连接'));
      await tester.tap(find.text('手动连接'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('连接工作台'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('production entry asks for a real connection', (tester) async {
    await tester.pumpWidget(const RoveApp());
    expect(find.text('扫码配对'), findsOneWidget);
    expect(find.text('电脑服务地址'), findsNothing);
    expect(find.text('接回你的工作'), findsOneWidget);
    expect(find.text('运行核心状态机测试'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('unknown code languages remain readable', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: CodeBlock('hello', language: 'unknown-language')),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('复制'), findsOneWidget);
  });

  test(
    'real native core fences duplicate submission, retries, and disconnection',
    () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final sockets = <WebSocket>[];
      final received = <Json>[];
      const counts = {
        'inputTokens': 89,
        'cachedInputTokens': 7,
        'outputTokens': 11,
        'reasoningOutputTokens': 2,
        'totalTokens': 100,
      };
      const usage = {
        'total': counts,
        'last': counts,
        'modelContextWindow': 4096,
      };
      final submitted = Completer<void>(), release = Completer<void>();
      var failFirst = true;
      server.listen((request) async {
        if (WebSocketTransformer.isUpgradeRequest(request)) {
          final socket = await WebSocketTransformer.upgrade(request);
          sockets.add(socket);
          socket.listen((dynamic raw) {
            final frame = jsonDecode(raw as String) as Json;
            if (frame['type'] == 'authenticate')
              socket.add(jsonEncode({'type': 'authenticated'}));
            if (frame['type'] == 'subscribe') {
              socket.add(
                jsonEncode({
                  'type': 'summary',
                  'task': {'id': 'second', 'updated_at_ms': 999},
                }),
              );
              socket.add(
                jsonEncode({
                  'type': 'task_snapshot',
                  'task': {
                    'id': 'thread',
                    'runtime_epoch': 'epoch',
                    'history_generation': 'g',
                    'title': 'Real test',
                    'workspace': {'id': 'w', 'name': 'Fixture', 'path': '/tmp'},
                    'model': 'model',
                    'status': 'idle',
                    'turn_id': null,
                    'items': [],
                    'requests': [],
                    'error': null,
                    'updated_at_ms': 0,
                    'cursor': '9007199254740993',
                  },
                }),
              );
              socket.add(
                jsonEncode({
                  'type': 'update',
                  'task_id': 'thread',
                  'cursor': '9007199254740994',
                  'event': {
                    'type': 'state',
                    'task': {
                      'runtime_epoch': 'epoch',
                      'history_generation': 'g',
                      'model': 'updated',
                    },
                    'requests': [],
                    'effort': 'high',
                    'token_usage': usage,
                  },
                }),
              );
              socket.add(jsonEncode({'type': 'caught_up'}));
            }
          });
          return;
        }
        Json result = {};
        switch (request.uri.path) {
          case '/v1/identity':
            result = {'control': true};
          case '/v1/workbench':
            result = {
              'tasks': [
                {'id': 'first', 'updated_at_ms': 2},
                {'id': 'second', 'updated_at_ms': 1},
              ],
              'capabilities': {},
            };
          case '/v1/notifications':
            result = {'items': []};
          case '/v1/tasks/thread/messages':
            received.add(
              jsonDecode(await utf8.decoder.bind(request).join()) as Json,
            );
            if (failFirst) {
              submitted.complete();
              await release.future;
              failFirst = false;
              request.response.statusCode = 503;
              result = {
                'code': 'uncertain',
                'message': 'Confirm original command',
              };
            } else {
              result = {'status': 'native_accepted'};
            }
        }
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(result));
        await request.response.close();
      });
      final projection = await Projection.open();
      final controller = RoveController(
        RoveTransport(
          'http://127.0.0.1:${server.port}',
          'test-token-123456789',
        ),
        projection,
      );
      try {
        await controller.start(deepLink: 'thread');
        final fresh = Completer<void>();
        void changed() {
          if (controller.connected && !fresh.isCompleted) fresh.complete();
        }

        controller.addListener(changed);
        changed();
        await fresh.future.timeout(const Duration(seconds: 5));
        expect(controller.task?['token_usage'], usage);
        expect(controller.task?['model'], 'updated');
        expect(controller.task?['effort'], 'high');
        expect(controller.tasks.map((task) => task['id']).toList(), [
          'first',
          'second',
        ]);
        final attempt = controller.command('messages', data: {'text': 'hello'});
        final failure = expectLater(attempt, throwsA(isA<ApiFailure>()));
        await submitted.future;
        await expectLater(
          controller.command('messages', data: {'text': 'hello'}),
          throwsStateError,
        );
        release.complete();
        await failure;
        await controller.command('messages', data: {'text': 'hello'});
        expect(received.length, 2);
        expect(received[0]['command_id'], received[1]['command_id']);
        expect(received[1]['runtime_epoch'], 'epoch');
        expect(received[1]['history_generation'], 'g');
        await controller.pause();
        await expectLater(controller.command('interrupt'), throwsStateError);
        controller.removeListener(changed);
      } finally {
        if (!release.isCompleted) release.complete();
        controller.dispose();
        for (final socket in sockets) {
          await socket.close();
        }
        await server.close(force: true);
        HttpOverrides.global = previous;
      }
    },
  );
}
