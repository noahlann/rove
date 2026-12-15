import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rove/core/controller.dart';
import 'package:rove/core/machines.dart';
import 'package:rove/core/projection.dart';
import 'package:rove/core/transport.dart';
import 'package:rove/features/live/home.dart';
import 'package:rove/features/live/connection.dart';
import 'package:rove/design/theme.dart';
import 'package:rove/native/platform_bridge.dart';

const a = MachineProfile(
  'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  'https://one.example',
  'fixture-aaaaaaaa',
  alias: '办公室',
);
const b = MachineProfile(
  'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  'https://two.example',
  'fixture-bbbbbbbb',
  alias: '家里',
);
final book = MachineBook([a, b]);
const route = '11111111111111111111111111111111';
const platform = MethodChannel('com.lan.rove/platform');

class _Projection implements Projection {
  @override
  Future<Json> apply(Json frame) async => {};
  @override
  Future<void> close() async {}
}

class _Transport extends RoveTransport {
  _Transport(this.profile) : super(profile.endpoint, profile.token);
  final MachineProfile profile;
  final calls = <String>[];
  bool push = true;
  final registered = <String>[];
  bool permission = false;
  Json get notice => {
    'id': 'same',
    'task_id': 'thread',
    'kind': permission ? 'native_permission' : 'completed',
    'status': permission ? 'open' : 'completed',
    'created_at_ms': profile == a ? 1 : 2,
    'result_title': '结果${profile.alias}',
    'answer': '答复${profile.alias}',
  };
  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) async {
    calls.add(path);
    switch (Uri.parse(path).path) {
      case '/v1/identity':
        return {'machine_id': profile.id};
      case '/v1/push/device':
        if (body != null) {
          push = body['enabled'];
          if (push) registered.add(body['token']);
        }
        return {
          'paired': true,
          'configured': true,
          'enabled': push,
          'preview': false,
        };
      case '/v1/notifications':
        return {
          'items': [notice],
          'unread_count': 1,
        };
      case '/v1/push/route/$route':
      case '/v1/notifications/same':
        return notice;
      case '/v1/permissions/same':
        return {'provider': 'Codex', 'tool': 'Read'};
      case '/v1/workbench/history':
        return {
          'items': [
            {
              'id': 'thread',
              'title': '历史${profile.alias}',
              'status': 'offline',
            },
          ],
        };
      default:
        return {};
    }
  }
}

RoveController owner(MachineProfile p) =>
    RoveController(_Transport(p), _Projection())
      ..identity = {'machine_id': p.id, 'control': true}
      ..connected = true
      ..tasks.add({
        'id': 'thread',
        'title': '会话${p.alias}',
        'updated_at_ms': p == a ? 1 : 2,
        'status': 'idle',
      })
      ..drafts['thread'] = [
        {'text': p.alias},
      ];

void main() {
  test('duplicate hostnames are distinct until renamed or disconnected', () {
    final homes = MachineBook([a.withAlias('Studio'), b.withAlias('studio')]);
    final fleet = MachineFleet(homes);
    addTearDown(fleet.dispose);
    final one = owner(a), two = owner(b);
    fleet.attach(one);
    expect(fleet.name(one), 'Studio');
    fleet.attach(two);
    expect(fleet.name(one), 'Studio · aaaaaa');
    expect(fleet.name(two), 'studio · bbbbbb');
    expect(homes.label(homes.primary!), fleet.name(one));
  });

  testWidgets(
    'reconnect caches authenticated names in one write and preserves aliases',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      var writes = 0;
      String? saved;
      messenger.setMockMethodCallHandler(platform, (call) async {
        if (call.method == 'readDeviceCredential') return saved;
        if (call.method == 'storeDeviceCredential') {
          saved = call.arguments['value'];
          writes++;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(platform, null));
      final fleet = MachineFleet(
        MachineBook([a, b.withAlias('')], b.id),
        dial: (p) async =>
            owner(p)
              ..identity['machine_name'] = p.id == a.id ? 'Studio' : 'Notebook',
      );
      addTearDown(fleet.dispose);
      final owners = await Future.wait(fleet.book.entries.map(fleet.ensure));
      expect(fleet.name(owners.first), '办公室');
      expect(fleet.name(owners.last), 'Notebook');
      final restored = MachineBook.decode(saved);
      expect(writes, 1);
      expect(restored.primary!.name, 'Notebook');
      expect(restored.byId(a.id)!.withAlias('').name, 'Studio');
      expect(restored.byId(a.id)!.token, a.token);
    },
  );

  testWidgets(
    'saved machines use names and a single address line, rename offline',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(376, 810);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      const endpoint = 'https://very-long-workstation-address.example.com';
      final messenger = tester.binding.defaultBinaryMessenger;
      String saved = MachineBook([
        a,
        MachineProfile(b.id, endpoint, b.token, machineName: 'Notebook'),
      ], a.id).encode();
      messenger.setMockMethodCallHandler(platform, (call) async {
        if (call.method == 'readDeviceCredential') return saved;
        if (call.method == 'hasLaunchRequest') return false;
        if (call.method == 'storeDeviceCredential')
          saved = call.arguments['value'];
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(platform, null));
      await tester.pumpWidget(
        MaterialApp(
          theme: RoveTheme.build(Brightness.light),
          home: ConnectionPage(onToggleTheme: () {}),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('办公室'), findsOneWidget);
      expect(find.text('Notebook'), findsOneWidget);
      expect(tester.widget<Text>(find.text(endpoint)).maxLines, 1);
      expect(find.text('默认'), findsOneWidget);
      expect(find.text('连接全部电脑'), findsOneWidget);
      await tester.tap(find.byTooltip('管理 Notebook'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('修改备注'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '书房');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.text('书房'), findsOneWidget);
      expect(MachineBook.decode(saved).byId(b.id)!.machineName, 'Notebook');
      expect(MachineBook.decode(saved).primary!.id, a.id);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'large secure books survive a failed page write and shrink back to one slot',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final slots = <String, String>{};
      var failWrite = false;
      messenger.setMockMethodCallHandler(platform, (call) async {
        final slot = call.arguments?['slot'] as String? ?? 'root';
        if (call.method.startsWith('read')) return slots[slot];
        if (call.method.startsWith('delete')) {
          slots.remove(slot);
          return null;
        }
        if (failWrite && slot.endsWith('.1'))
          throw PlatformException(code: 'disk_full');
        final value = call.arguments['value'] as String;
        expect(utf8.encode(value).length, lessThanOrEqualTo(8192));
        slots[slot] = value;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(platform, null));
      const bridge = RovePlatformBridge();
      final large = MachineBook([
        for (var i = 0; i < 160; i++)
          MachineProfile(
            'machine-$i',
            'https://host-$i.example',
            'fixture-device-$i',
            alias: '开发机 $i',
          ),
      ], 'machine-155');
      await large.save();
      expect(slots.length, greaterThan(2));
      expect(
        MachineBook.decode(await bridge.readDeviceCredential()).primary!.alias,
        '开发机 155',
      );
      final committed = Map.of(slots);
      failWrite = true;
      await expectLater(
        large.without(large.primary!.endpoint).save(),
        throwsA(isA<PlatformException>()),
      );
      expect(slots, committed);
      expect(await bridge.readDeviceCredential(), large.encode());
      failWrite = false;
      await large.withProfile(a).save();
      expect(
        MachineBook.decode(await bridge.readDeviceCredential()).entries.length,
        161,
      );
      await book.save();
      expect(slots.keys, ['root']);
      await MachineBook().save();
      expect(slots, isEmpty);
    },
  );
  test(
    'legacy slot migrates only after identification, preserves order and other tokens',
    () {
      final old = MachineBook.decode(
        jsonEncode({'endpoint': a.endpoint, 'token': a.token}),
      );
      expect(old.primary!.id, isEmpty);
      final next = old.withProfile(a).withProfile(b);
      final restored = MachineBook.decode(
        MachineBook(next.entries.reversed.toList(), a.id).encode(),
      );
      expect(restored.entries.first.id, b.id);
      expect(restored.primary!.alias, a.alias);
      expect(restored.without(a.endpoint).primary!.token, b.token);
      expect(restored.without(a.endpoint).preferred, isEmpty);
      expect(
        () => next.withProfile(MachineProfile('new', a.endpoint, b.token)),
        throwsStateError,
      );
      expect(
        () => MachineBook([
          MachineProfile(a.id, a.endpoint, 't' * 8200),
        ]).encode(),
        throwsStateError,
      );
    },
  );
  test(
    'controller refuses a mismatched machine before opening a socket',
    () async {
      final c = owner(a);
      addTearDown(c.dispose);
      await expectLater(c.start(expectedMachine: b.id), throwsStateError);
      expect(c.selected, isNull);
    },
  );
  test(
    'one slow machine cannot delay a healthy peer or cause duplicate dials',
    () async {
      final slow = Completer<RoveController>();
      var count = 0;
      final fleet = MachineFleet(
        book,
        dial: (p) async {
          count++;
          return p == a ? slow.future : owner(b);
        },
      );
      addTearDown(fleet.dispose);
      final first = await fleet.firstAvailable();
      expect(first.identity['machine_id'], b.id);
      final waiting = fleet.ensure(a);
      expect(count, 2);
      slow.completeError(StateError('offline'));
      await expectLater(waiting, throwsStateError);
      expect(fleet.errors.keys, [a.endpoint]);
      expect(fleet.find(b.id), same(first));
      expect(first.disposed, isFalse);
    },
  );

  test(
    'one client connects to twelve servers, receives colliding notices and reconnects independently',
    () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      final servers = <HttpServer>[];
      final sockets = <String, WebSocket>{};
      final profiles = <MachineProfile>[];
      MachineFleet? live;
      try {
        final all = [
          ...book.entries,
          for (var i = 0; i < 10; i++)
            MachineProfile(
              'extra-$i',
              'https://extra-$i.example',
              'fixture-device-$i',
              alias: '电脑 $i',
            ),
        ];
        for (final p in all) {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          servers.add(server);
          profiles.add(
            MachineProfile(p.id, 'http://127.0.0.1:${server.port}', p.token),
          );
          server.listen((request) async {
            if (WebSocketTransformer.isUpgradeRequest(request)) {
              final socket = await WebSocketTransformer.upgrade(request);
              sockets[p.id] = socket;
              socket.listen((raw) {
                final frame = jsonDecode(raw as String) as Json;
                if (frame['type'] == 'authenticate') {
                  expect(frame['token'], p.token);
                  socket.add(jsonEncode({'type': 'authenticated'}));
                } else if (frame['type'] == 'subscribe') {
                  expect(frame['session_id'], '*');
                  socket.add(jsonEncode({'type': 'caught_up'}));
                }
              });
              return;
            }
            expect(
              request.headers.value(HttpHeaders.authorizationHeader),
              'Bearer ${p.token}',
            );
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode(switch (request.uri.path) {
                '/v1/identity' => {'machine_id': p.id},
                '/v1/notifications' => {'items': []},
                _ => <String, dynamic>{},
              }),
            );
            await request.response.close();
          });
        }
        final machines = live = MachineFleet(MachineBook(profiles));
        Future<void> until(bool Function() check) async {
          final ready = Completer<void>();
          void update() {
            if (!ready.isCompleted && check()) ready.complete();
          }

          machines.addListener(update);
          try {
            update();
            await ready.future.timeout(const Duration(seconds: 5));
          } finally {
            machines.removeListener(update);
          }
        }

        await machines.firstAvailable();
        await until(
          () =>
              machines.connected.length == all.length &&
              machines.connected.every((c) => c.connected),
        );
        final ca = machines.find(a.id)!, cb = machines.find(b.id)!;
        void send(MachineProfile p, String id) => sockets[p.id]!.add(
          jsonEncode({
            'type': 'notification',
            'notification': {
              'id': id,
              'summary': p.alias,
              'status': 'completed',
            },
          }),
        );
        for (final p in all) {
          send(p, 'same');
        }
        await until(() => machines.connected.every((c) => c.unreadCount == 1));
        for (final p in all) {
          expect(machines.find(p.id)!.notifications.single['summary'], p.alias);
        }
        expect(ca.notifications.single['summary'], a.alias);
        expect(cb.notifications.single['summary'], b.alias);
        final healthy = sockets[b.id];
        await sockets[a.id]!.close();
        await until(() => !ca.connected);
        send(b, 'next');
        await until(() => cb.unreadCount == 2);
        await until(() => ca.connected);
        expect(sockets[b.id], same(healthy));
        expect(cb.connected, isTrue);
      } finally {
        live?.dispose();
        for (final socket in sockets.values) {
          await socket.close();
        }
        for (final server in servers) {
          await server.close(force: true);
        }
        HttpOverrides.global = previous;
      }
    },
  );

  late MachineFleet fleet;
  late RoveController one, two;
  late _Transport x, y;
  String? stored;
  var token = 'fixture-push';
  Json? pending;
  Future<void> mount(
    WidgetTester tester, {
    Object? launch,
    bool permission = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 812);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(platform, (call) async {
      switch (call.method) {
        case 'notificationEnabled':
          return true;
        case 'registerPush':
          return token;
        case 'localAlerts':
        case 'toolSheets':
          return false;
        case 'notificationPresentation':
          return {'pushSupported': true};
        case 'readDeviceCredential':
          return stored;
        case 'storeDeviceCredential':
          stored = call.arguments['value'];
          return null;
        case 'consumeLaunchRequest':
          final next = pending;
          pending = null;
          return next;
        default:
          fail('Unexpected method ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(platform, null));
    one = owner(a);
    two = owner(b);
    x = one.transport as _Transport;
    y = two.transport as _Transport;
    x.permission = y.permission = permission;
    fleet = MachineFleet(book)
      ..attach(one)
      ..attach(two);
    await tester.pumpWidget(
      MaterialApp(
        home: LiveHome(
          controller: one,
          fleet: fleet,
          launch: launch,
          onToggleTheme: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> signal(WidgetTester tester, String event) async {
    unawaited(
      tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        platform.name,
        platform.codec.encodeMethodCall(MethodCall(event)),
        (_) {},
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'aggregate history and sessions, explicit target and independent drafts',
    (tester) async {
      await mount(tester);
      expect(
        tester.getTopLeft(find.text('会话家里')).dy,
        lessThan(tester.getTopLeft(find.text('会话办公室')).dy),
      );
      await tap(tester, find.text('新建会话'));
      expect(find.text('选择执行电脑'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tap(tester, find.text('历史'));
      expect(find.text('历史办公室'), findsOneWidget);
      expect(find.text('历史家里'), findsOneWidget);
      await tap(tester, find.byTooltip('切换电脑'));
      await tap(tester, find.text('家里'));
      expect(find.text('历史办公室'), findsNothing);
      expect(find.text('历史家里'), findsOneWidget);
      expect(one.drafts['thread']!.single['text'], a.alias);
      expect(two.drafts['thread']!.single['text'], b.alias);
    },
  );
  testWidgets(
    'token rotation reaches both and same-id notice is read only on its owner',
    (tester) async {
      await mount(tester);
      expect(x.registered, [token]);
      expect(y.registered, [token]);
      token = 'rotated';
      await signal(tester, 'pushTokenChanged');
      expect(x.registered.last, token);
      expect(y.registered.last, token);
      await tap(tester, find.text('待处理'));
      await tap(tester, find.byTooltip('标为已读').first);
      expect(y.calls, contains('/v1/notifications/same/read'));
      expect(x.calls, isNot(contains('/v1/notifications/same/read')));
      expect(one.unreadCount, 1);
      expect(two.unreadCount, 0);
      await tap(tester, find.text('全部已读'));
      expect(one.unreadCount, 0);
    },
  );
  testWidgets(
    'same route on a second machine opens its own answer on cold and warm taps',
    (tester) async {
      await mount(tester, launch: (machine: b.id, route: route));
      expect(find.text('家里 · 结果家里'), findsOneWidget);
      expect(x.calls, isNot(contains('/v1/push/route/$route')));
      await tester.pageBack();
      await tester.pumpAndSettle();
      pending = {'machine_id': a.id, 'rove_route': route};
      await signal(tester, 'launchAvailable');
      expect(find.text('办公室 · 结果办公室'), findsOneWidget);
      expect(x.calls, contains('/v1/push/route/$route'));
    },
  );
  testWidgets('unpaired launch never falls back to an active computer', (
    tester,
  ) async {
    await mount(tester, launch: (machine: 'unknown', route: route));
    expect(find.textContaining('请先配对'), findsOneWidget);
    expect([...x.calls, ...y.calls], isNot(contains('/v1/push/route/$route')));
  });
  testWidgets('approval details and decision stay with the source', (
    tester,
  ) async {
    await mount(
      tester,
      launch: (machine: b.id, route: route),
      permission: true,
    );
    expect(find.text('家里 · Codex · Read'), findsOneWidget);
    await tap(tester, find.text('拒绝'));
    expect(y.calls.where((s) => s == '/v1/permissions/same').length, 2);
    expect(x.calls, isNot(contains('/v1/permissions/same')));
  });
  testWidgets(
    'management writes one secure book; forgetting affects only selected push',
    (tester) async {
      await mount(tester);
      await tap(tester, find.byTooltip('切换电脑'));
      await tap(tester, find.byTooltip('管理 家里'));
      await tap(tester, find.text('设为默认'));
      expect(MachineBook.decode(stored).preferred, b.id);
      await tap(tester, find.byTooltip('管理 家里'));
      await tap(tester, find.text('上移'));
      expect(MachineBook.decode(stored).entries.first.id, b.id);
      await tap(tester, find.byTooltip('管理 办公室'));
      await tap(tester, find.text('移除电脑'));
      await tap(tester, find.text('移除'));
      expect(one.disposed, isTrue);
      expect(two.disposed, isFalse);
      expect(x.push, isFalse);
      expect(y.push, isTrue);
      expect(MachineBook.decode(stored).entries.single.id, b.id);
    },
  );
}
