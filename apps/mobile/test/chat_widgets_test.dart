import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:rove/core/controller.dart';
import 'package:rove/core/projection.dart';
import 'package:rove/core/transport.dart';
import 'package:rove/domain/view_models.dart';
import 'package:rove/design/theme.dart';
import 'package:rove/features/live/rich_content.dart';
import 'package:rove/features/live/task_page.dart';
import 'package:rove/features/live/voice.dart';
import 'package:rove/features/live/transcript.dart';
import 'package:rove/features/live/home.dart';
import 'package:rove/features/live/terminal_page.dart';
import 'package:rove/features/live/new_session.dart';
import 'package:rove/features/live/directory_picker.dart';
import 'package:rove/features/live/file_preview.dart';
import 'package:rove/features/live/slash_commands.dart';

class _Core implements Projection {
  @override
  Future<Json> apply(Json frame) async => {
    'runtime_epoch': 'epoch',
    'history_generation': 'g',
  };
  @override
  Future<void> close() async {}
}

class _Transport extends RoveTransport {
  _Transport() : super('http://127.0.0.1:4786', 'fixture-token-123456');
  final completion = Completer<Json>();
  final submitted = <Json>[];
  String? lastCommand;
  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) {
    lastCommand = path;
    submitted.add(body!);
    return completion.future;
  }
}

class _PushTransport extends _Transport {
  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) async {
    expect(path, '/v1/push/device');
    return {
      'configured': true,
      'enabled': true,
      'paired': true,
      'test': true,
      'requested_category': 'WORK',
    };
  }
}

class _HomeTransport extends _PushTransport {
  int reloads = 0;
  final searches = <Uri>[];
  Completer<Json>? delayedHistory;

  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) async {
    final uri = Uri.parse(path);
    if (uri.path == '/v1/notifications') {
      reloads++;
      return {'items': []};
    }
    if (uri.path == '/v1/workbench/history') {
      searches.add(uri);
      if (delayedHistory != null) return delayedHistory!.future;
      return {'items': []};
    }
    return super.request(path, body: body, method: method, bytes: bytes);
  }
}

class _HistoryTransport extends _Transport {
  final requests = <(Uri, Completer<Json>)>[];
  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) {
    final page = Completer<Json>();
    requests.add((Uri.parse(path), page));
    return page.future;
  }
}

class _Notices extends _Transport {
  final page = Completer<Json>();
  String? path;
  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) {
    this.path = path;
    return page.future;
  }
}

class _ImageTransport extends _Transport {
  String? lastRawPath;
  final image = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLttAAAAABJRU5ErkJggg==',
  );
  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) async {
    if (path.endsWith('/uploads')) return {'id': 'image', 'received': 0};
    if (path.contains('/chunks'))
      return {'state': 'ready', 'received': image.length};
    submitted.add(body!);
    return {'status': 'native_accepted'};
  }

  @override
  Future<Uint8List> raw(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
    int limit = 10 * 1024 * 1024,
  }) async {
    lastRawPath = path;
    return image;
  }
}

RoveController controller(_Transport transport) =>
    RoveController(transport, _Core())
      ..identity = {'control': true, 'machine_id': 'machine'}
      ..selected = 'thread'
      ..connected = true
      ..task = {
        'id': 'thread',
        'runtime_epoch': 'epoch',
        'history_generation': 'g',
        'title': 'Fixture',
        'model': 'model',
        'status': 'idle',
        'requests': [],
        'workspace': {'name': 'Fixture'},
      };

class _Terminals extends _Transport {
  int observations = 0;
  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) async {
    if (body != null) {
      submitted.add(body);
      throw const ApiFailure('fixture unavailable');
    }
    if (path == '/v1/terminals') {
      return {
        'profiles': [
          for (final id in ['claude', 'grok'])
            {
              'id': id,
              'installed': true,
              'resume': true,
              'background_attach': id == 'claude',
            },
        ],
      };
    }
    expect(path, '/v1/observations');
    observations++;
    return {
      'items': [
        {'provider': 'claude', 'native_session_id': 'invalid'},
        {
          'provider': 'claude',
          'native_session_id': '12345678-1234-1234-1234-123456789012',
          'kind': 'session_start',
        },
        {
          'provider': 'grok',
          'native_session_id': '87654321-1234-1234-1234-123456789012',
          'kind': 'session_end',
        },
      ],
    };
  }
}

class _VoiceTransport extends _Transport {
  int uploads = 0;
  bool fail = false;
  @override
  Future<Json> request(
    String path, {
    Json? body,
    String method = 'GET',
    Uint8List? bytes,
  }) async {
    if (path == '/v1/voice') return {'transcription': true};
    if (path == '/v1/tasks/thread/messages') {
      submitted.add(body!);
      return {'status': 'native_accepted'};
    }
    if (path.startsWith('/v1/notifications/')) {
      return {
        'task_id': 'thread',
        'runtime_epoch': 'epoch',
        'history_generation': 'g',
        'turn_id': path.split('/').last,
        'answer': '这轮的结果',
      };
    }
    if (path == '/v1/voice/transcribe') {
      uploads++;
      expect(method, 'POST');
      expect(bytes!.length, 684);
      expect(ascii.decode(bytes.sublist(0, 4)), 'RIFF');
      if (fail) throw const ApiFailure('offline');
      return {'text': '修复 Flutter'};
    }
    throw StateError('unexpected request $path');
  }
}

void main() {
  test('Codex slash catalog is searchable and complete', () {
    expect(codexCommands, containsPair('/clear', isA<String>()));
    expect(codexCommands, containsPair('/debug-config', isA<String>()));
    expect(codexCommands, containsPair('/plugins', isA<String>()));
    expect(
      slashMatches(codexCommands, '/debug').map((entry) => entry.key),
      contains('/debug-config'),
    );
  });

  testWidgets('native slash palette returns an explicit terminal marker', (
    tester,
  ) async {
    String? choice;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              choice = await slashPalette(
                context,
                direct: const {'/clear': '清空上下文'},
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('原生终端'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'diff');
    await tester.pumpAndSettle();
    await tester.tap(find.text('/diff'));
    await tester.pumpAndSettle();
    expect(choice, '/native:/diff');
  });

  testWidgets(
    'directory picker browses the computer and returns the exact nested path',
    (tester) async {
      final transport = _HistoryTransport();
      final c = controller(transport);
      addTearDown(c.dispose);
      final root = <String, dynamic>{
        'id': 'repo',
        'name': 'Repo',
        'path': '/project',
      };
      c.workbench = {
        'workspaces': [root],
      };
      Json? picked;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  picked = await showModalBottomSheet<Json>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) =>
                        DirectoryPicker(controller: c, current: root),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('文件系统'), findsOneWidget);
      await tester.tap(find.text('Repo'));
      await tester.pump();
      expect(transport.requests.last.$1.queryParameters, {'path': 'project'});
      transport.requests.last.$2.complete({'items': []});
      await tester.pumpAndSettle();
      for (final label in ['上一级', 'A + B']) {
        await tester.tap(
          label == '上一级' ? find.byTooltip(label) : find.text(label),
        );
        await tester.pump();
        final (uri, response) = transport.requests.last;
        expect(uri.path, '/v1/workspaces/directories');
        expect(uri.queryParameters, {'path': label == '上一级' ? '' : 'A + B'});
        response.complete({
          'items': [
            if (label == '上一级') {'name': 'A + B'},
          ],
        });
        await tester.pumpAndSettle();
      }
      await tester.tap(find.text('使用此目录'));
      await tester.pumpAndSettle();
      expect(picked?['id'], 'dir:/A + B');
      expect(transport.requests, hasLength(3));
    },
  );

  testWidgets(
    'session can start with no workspace list and an unregistered directory',
    (tester) async {
      final transport = _Terminals();
      final c = controller(transport);
      addTearDown(c.dispose);
      Json? choice;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  choice = await showModalBottomSheet<Json>(
                    context: context,
                    isScrollControlled: true,
                    builder: (_) => NewSessionSheet(controller: c),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('工作目录'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('指定目录'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '/mnt/d/other repo');
      await tester.tap(find.text('使用此目录'));
      await tester.pumpAndSettle();
      expect(find.text('/mnt/d/other repo'), findsOneWidget);
      await tester.tap(find.text('创建会话'));
      await tester.pumpAndSettle();
      expect(choice, {'workspace_id': 'dir:/mnt/d/other repo'});
      expect(transport.submitted, isEmpty);
    },
  );

  testWidgets(
    'execution steps collapse together but keep final answers and failures visible',
    (tester) async {
      final c = controller(_Transport());
      addTearDown(c.dispose);
      c.task!['goal'] = {'objective': 'long goal', 'status': 'active'};
      c.workbench = {
        'capabilities': {'goals': true},
      };
      void add(String kind, String text, {String status = 'completed'}) {
        c.itemIds.add(kind);
        c.items[kind] = ValueNotifier<Json>({
          'kind': kind,
          'id': kind,
          'text': text,
          'status': status,
          if (kind == 'command') 'command': 'pwd',
        });
      }

      add('progress', 'first progress message');
      add('command', 'detailed failure', status: 'failed');
      add('subagent', 'subagent finished');
      add('assistant', 'final reply');
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.pumpAndSettle();
      expect(find.textContaining('已同步'), findsNothing);
      expect(find.textContaining('long goal'), findsNothing);
      expect(find.text('first progress message'), findsNothing);
      expect(find.text('subagent finished'), findsNothing);
      expect(find.text('final reply'), findsOneWidget);
      final group = find.text('执行记录 · 3 项 · 1 项失败');
      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(find.text('first progress message'), findsOneWidget);
      expect(find.text('subagent finished'), findsOneWidget);
      await tester.tap(find.text('pwd'));
      await tester.pumpAndSettle();
      expect(find.text('detailed failure'), findsOneWidget);
      await tester.tap(find.byTooltip('会话操作'));
      await tester.pumpAndSettle();
      expect(find.text('long goal'), findsOneWidget);
    },
  );

  test(
    'subagent tree handles grandchildren, missing parents and identical IDs on different computers',
    () {
      final a = controller(_Transport()), b = controller(_Transport());
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      Json child(String id, String parent) => {
        'id': id,
        'subagent': {'parent_id': parent},
      };
      final tree = sessionTree([
        (owner: a, data: child('grandchild', 'child')),
        (owner: a, data: child('child', 'root')),
        (owner: b, data: child('child', 'root')),
        (owner: a, data: <String, dynamic>{'id': 'root'}),
      ]);
      expect(
        tree.where((r) => r.owner == a).map((r) => (r.data['id'], r.depth)),
        [('root', 0), ('child', 1), ('grandchild', 2)],
      );
      expect(tree.first.owner, b);
      expect(tree.first.depth, 1);
    },
  );

  testWidgets(
    'manual entry reads only matching notifications after the transcript is visible',
    (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final transport = _Transport()..completion.complete({});
      final c = controller(transport)..unreadCount = 3;
      addTearDown(c.dispose);
      const event = {
        'kind': 'completed',
        'status': 'completed',
        'runtime_epoch': 'epoch',
        'task_id': 'thread',
      };
      c.notifications.addAll([
        <String, dynamic>{...event, 'id': 'selected'},
        <String, dynamic>{...event, 'id': 'old', 'runtime_epoch': 'other'},
        <String, dynamic>{...event, 'id': 'elsewhere', 'task_id': 'other'},
      ]);
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.pumpAndSettle();
      expect(transport.lastCommand, '/v1/notifications/selected/read');
      expect(transport.submitted, hasLength(1));
      expect(c.unreadCount, 2);
    },
  );

  testWidgets(
    'entry reads older pages at the observed time boundary just once',
    (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      final transport = _Transport()..completion.complete({'unread_count': 1});
      final c = controller(transport)..unreadCount = 70;
      addTearDown(c.dispose);
      c.notifications.add({
        'id': 'different',
        'kind': 'completed',
        'status': 'completed',
        'runtime_epoch': 'epoch',
        'task_id': 'elsewhere',
        'created_at_ms': 100,
      });
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.pumpAndSettle();
      expect(transport.lastCommand, '/v1/notifications/read-session');
      expect(transport.submitted.single, {
        'task_id': 'thread',
        'runtime_epoch': 'epoch',
        'through_ms': 100,
      });
      expect(c.unreadCount, 1);
      expect(c.notifications.single['read_at_ms'], isNull);
    },
  );

  testWidgets(
    'mobile agent picker lists parent and direct children without discarding draft',
    (tester) async {
      final c = controller(_Transport());
      addTearDown(c.dispose);
      c.task!['subagent'] = {'parent_id': 'root', 'name': 'Scout'};
      c.tasks.addAll([
        {'id': 'root', 'title': 'Parent task'},
        {
          'id': 'child',
          'title': 'Subtask',
          'subagent': {'parent_id': 'thread', 'name': 'Review'},
        },
        {'id': 'unrelated', 'title': 'Other task'},
      ]);
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.enterText(find.byKey(const ValueKey('chat-editor')), '草稿');
      await tester.tap(find.byTooltip('Agent 层级'));
      await tester.pumpAndSettle();
      expect(find.text('Parent task'), findsOneWidget);
      expect(find.text('子 Agent · Review'), findsOneWidget);
      expect(find.text('Other task'), findsNothing);
      expect(c.drafts['thread']!.last['text'], '草稿');
    },
  );

  testWidgets('paste replaces only selection and overflow keeps the draft', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    var paste = '两\n行';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? {'text': paste} : null,
    );
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final c = controller(_Transport());
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
    final editor = find.byKey(const ValueKey('chat-editor'));
    await tester.enterText(editor, 'abc');
    final text = tester.widget<TextField>(editor).controller!;
    text.selection = const TextSelection(baseOffset: 1, extentOffset: 2);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('粘贴'));
    await tester.pumpAndSettle();
    expect(text.text, 'a两\n行c');
    expect(text.selection.baseOffset, 4);
    paste = '长' * 3000;
    await tester.tap(find.byTooltip('粘贴'));
    await tester.pumpAndSettle();
    expect(text.text, 'a两\n行c');
    expect(find.textContaining('粘贴失败'), findsOneWidget);
  });

  testWidgets(
    'activity follows the current item and failed turn exposes diagnostic',
    (tester) async {
      final c = controller(_Transport());
      addTearDown(c.dispose);
      c.task!['status'] = 'running';
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      expect(find.text('思考中'), findsOneWidget);
      c.itemIds.add('command');
      c.items['command'] = ValueNotifier<Json>({
        'id': 'command',
        'kind': 'command',
        'status': 'running',
        'command': 'pwd',
      });
      c.leaveNotification();
      await tester.pumpAndSettle();
      expect(find.text('执行中 · pwd'), findsOneWidget);
      c.task!.addAll({'status': 'failed', 'error': 'service timeout'});
      c.leaveNotification();
      await tester.pumpAndSettle();
      expect(find.textContaining('service timeout'), findsOneWidget);
      expect(find.text('执行中 · pwd'), findsNothing);
    },
  );

  testWidgets(
    'dialogue sends only after explicit confirmation, with no draft step',
    (tester) async {
      const channel = MethodChannel('com.lan.rove/voice');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => switch (call.method) {
          'capabilities' => 'harmony',
          'finish' => {'text': '看看测试结果'},
          _ => null,
        },
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final transport = _VoiceTransport();
      final c = controller(transport);
      addTearDown(c.dispose);
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.tap(find.byTooltip('语音输入'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('对话朗读'));
      await tester.tap(find.text('结束录音'));
      await tester.pumpAndSettle();
      expect(transport.submitted, isEmpty);
      await tester.tap(find.text('发送并朗读'));
      await tester.pumpAndSettle();
      expect(transport.submitted.single['input'], [
        {'type': 'text', 'text': '看看测试结果'},
      ]);
      expect(find.text('等待本轮答复'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
    },
  );

  Future<_HomeTransport> openHome(
    WidgetTester tester, {
    bool pending = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 820);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final transport = _HomeTransport();
    final c = controller(transport)
      ..selected = null
      ..task = null;
    for (var i = 0; i < 32; i++) {
      c.tasks.add({
        'id': 'task-$i',
        'title': 'Session $i',
        'status': i.isEven ? 'running' : 'idle',
        'pending_count': pending && i == 0 ? 1 : 0,
      });
    }
    await tester.pumpWidget(
      MaterialApp(
        home: LiveHome(controller: c, onToggleTheme: () {}),
      ),
    );
    await tester.pumpAndSettle();
    return transport;
  }

  Future<void> swipe(WidgetTester tester, double dx, {Finder? from}) async {
    await tester.drag(from ?? find.byType(PageView), Offset(dx, 0));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'home tabs: thumb follows held drag and reversal before loading',
    (tester) async {
      final transport = await openHome(tester);
      final pager = find.byType(PageView);
      final thumb = find.byKey(const ValueKey('segment-indicator'));
      final controller = tester.widget<PageView>(pager).controller!;
      final start = tester.getCenter(thumb).dx;
      final step = tester.getSize(thumb).width;
      void checkThumb() {
        expect(
          tester.getCenter(thumb).dx,
          closeTo(start + step * controller.page!, 0.5),
        );
      }

      final drag = await tester.startGesture(tester.getCenter(pager));
      await drag.moveBy(const Offset(-30, 0));
      await drag.moveBy(const Offset(-110, 0));
      await tester.pump();
      expect(controller.page, inExclusiveRange(0.1, 0.5));
      checkThumb();
      await drag.moveBy(const Offset(-140, 0));
      await tester.pump();
      expect(controller.page, greaterThan(0.5));
      checkThumb();
      expect(transport.searches, isEmpty);
      await drag.moveBy(const Offset(270, 0));
      await tester.pump();
      checkThumb();
      await drag.up();
      await tester.pumpAndSettle();
      expect(transport.searches, isEmpty);
      expect(tester.getCenter(thumb).dx, closeTo(start, 0.5));
    },
  );

  testWidgets('home tabs: a slow history response cannot hold the selection', (
    tester,
  ) async {
    final transport = await openHome(tester);
    final history = transport.delayedHistory = Completer<Json>();
    final thumb = find.byKey(const ValueKey('segment-indicator'));
    final start = tester.getCenter(thumb).dx;
    final step = tester.getSize(thumb).width;
    await tester.tap(find.text('历史'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(tester.getCenter(thumb).dx, inExclusiveRange(start, start + step));
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pump();
    expect(transport.searches, hasLength(1));
    expect(tester.getCenter(thumb).dx, closeTo(start + step, 0.5));
    expect(history.isCompleted, isFalse);
    await tester.tap(find.text('当前'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 220));
    expect(tester.getCenter(thumb).dx, closeTo(start, 0.5));
    history.complete({'items': []});
    await tester.pumpAndSettle();
    expect(find.text('最近会话'), findsOneWidget);
    expect(tester.getCenter(thumb).dx, closeTo(start, 0.5));
  });

  testWidgets('home tabs: navigation follows the boundary before finger up', (
    tester,
  ) async {
    final transport = await openHome(tester);
    await tester.tap(find.text('归档'));
    await tester.pumpAndSettle();
    expect(transport.searches, hasLength(1));
    expect(transport.searches.single.queryParameters['archived'], 'true');
    final drag = await tester.startGesture(
      tester.getCenter(find.byType(PageView)),
    );
    await drag.moveBy(const Offset(-30, 0));
    await drag.moveBy(const Offset(-245, 0));
    await tester.pump();
    int tab() =>
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex;
    expect(tab(), 1);
    expect(transport.reloads, 0);
    await drag.moveBy(const Offset(260, 0));
    await tester.pump();
    expect(tab(), 0);
    await drag.up();
    await tester.pumpAndSettle();
    expect(transport.reloads, 0);
    expect(transport.searches, hasLength(1));
  });

  testWidgets('home tabs: body swipes, cancelled drags and cross-page taps', (
    tester,
  ) async {
    final transport = await openHome(tester);
    int tab() =>
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex;
    await swipe(tester, -64);
    expect(tab(), 0);
    expect(transport.searches, isEmpty);
    await swipe(tester, -285);
    expect(tab(), 0);
    expect(find.text('历史会话'), findsOneWidget);
    await swipe(tester, -285);
    expect(tab(), 0);
    expect(find.text('已归档'), findsOneWidget);
    expect(transport.searches, hasLength(2));
    expect(transport.reloads, 0);
    await swipe(tester, -285);
    expect(tab(), 1);
    expect(find.text('当前没有待处理事项'), findsOneWidget);
    await swipe(tester, -285);
    expect(tab(), 1);
    expect(find.text('暂无通知'), findsOneWidget);
    expect(transport.reloads, 1);
    await swipe(tester, -285);
    expect(tab(), 2);
    expect(find.text('我的电脑'), findsOneWidget);
    await tester.tap(find.text('会话'));
    await tester.pumpAndSettle();
    expect(tab(), 0);
    expect(find.text('已归档'), findsOneWidget);
    expect(transport.reloads, 1);
    await tester.tap(find.text('电脑'));
    await tester.pumpAndSettle();
    expect(tab(), 2);
    await swipe(tester, 285);
    expect(tab(), 1);
    expect(find.text('暂无通知'), findsOneWidget);
    expect(transport.reloads, 2);
    await swipe(tester, 285);
    expect(tab(), 1);
    expect(find.text('当前没有待处理事项'), findsOneWidget);
    await swipe(tester, 285);
    expect(tab(), 0);
    expect(find.text('已归档'), findsOneWidget);
    await swipe(tester, 285);
    expect(find.text('历史会话'), findsOneWidget);
    await swipe(tester, 285);
    expect(find.text('最近会话'), findsOneWidget);
    expect(tab(), 0);
  });

  testWidgets('home tabs: vertical scroll, filters and search survive swipes', (
    tester,
  ) async {
    await openHome(tester);
    await tester.tap(find.byTooltip('筛选会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('执行中').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('搜索会话'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Session');
    await tester.pumpAndSettle();
    final list = find.byKey(const PageStorageKey('sessions-live'));
    final scroll = find.descendant(of: list, matching: find.byType(Scrollable));
    double offset() =>
        tester.state<ScrollableState>(scroll.first).position.pixels;
    await tester.drag(list, const Offset(8, -345));
    await tester.pumpAndSettle();
    final before = offset();
    expect(before, greaterThan(250));
    await swipe(tester, -280);
    await swipe(tester, 280);
    expect(offset(), closeTo(before, 1));
    await tester.tap(find.text('电脑'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('会话'));
    await tester.pumpAndSettle();
    expect(offset(), closeTo(before, 1));
    final search = tester.widget<TextField>(find.byType(TextField));
    expect(search.controller!.text, 'Session');
    expect(search.focusNode!.hasFocus, isFalse);
    await swipe(tester, -120, from: find.text('历史'));
    await tester.tap(find.text('当前'));
    await tester.pumpAndSettle();
    expect(offset(), closeTo(before, 1));
    await tester.drag(list, const Offset(0, 345));
    await tester.pumpAndSettle();
    expect(find.text('执行中'), findsOneWidget);
    expect(find.text('Session 1'), findsNothing);
  });

  testWidgets(
    'home tabs: segment drags cross groups only at boundaries and card targets requests',
    (tester) async {
      final transport = await openHome(tester, pending: true);
      await swipe(tester, -100, from: find.text('历史'));
      expect(find.text('历史会话'), findsOneWidget);
      await swipe(tester, -100, from: find.text('历史'));
      expect(find.text('已归档'), findsOneWidget);
      expect(transport.searches.last.queryParameters['archived'], 'true');
      await swipe(tester, -100, from: find.text('历史'));
      expect(transport.searches, hasLength(2));
      expect(find.text('1 项请求'), findsOneWidget);
      expect(transport.reloads, 1);
      await swipe(tester, 100, from: find.text('请求 · 1'));
      expect(find.text('已归档'), findsOneWidget);
      await swipe(tester, 100, from: find.text('历史'));
      expect(find.text('历史会话'), findsOneWidget);
      await tester.tap(find.text('当前'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('有工作需要你处理'));
      await tester.pumpAndSettle();
      expect(find.text('1 项请求'), findsOneWidget);
      await swipe(tester, -100, from: find.text('通知'));
      expect(find.text('暂无通知'), findsOneWidget);
      await swipe(tester, 100, from: find.text('请求 · 1'));
      expect(find.text('1 项请求'), findsOneWidget);
      expect(transport.reloads, 2);
    },
  );

  testWidgets('home tabs: landscape search with an open keyboard', (
    tester,
  ) async {
    await openHome(tester);
    await tester.tap(find.byTooltip('搜索会话'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Session');
    tester.view.physicalSize = const Size(820, 390);
    tester.view.viewInsets = const FakeViewPadding(bottom: 210);
    addTearDown(tester.view.resetViewInsets);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final list = find.byKey(const PageStorageKey('sessions-live'));
    expect(tester.getSize(list).height, greaterThan(48));
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'Session',
    );
  });

  testWidgets('home tabs: resize to rail and back preserves selected page', (
    tester,
  ) async {
    await openHome(tester);
    await tester.tap(find.text('待处理'));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(1040, 780);
    await tester.pumpAndSettle();
    int rail() => tester
        .widget<NavigationRail>(find.byType(NavigationRail))
        .selectedIndex!;
    expect(rail(), 1);
    expect(find.text('暂无通知'), findsOneWidget);
    await swipe(tester, -660);
    expect(rail(), 2);
    await tester.tap(find.text('会话'));
    await tester.pumpAndSettle();
    expect(rail(), 0);
    tester.view.physicalSize = const Size(390, 820);
    await tester.pumpAndSettle();
    expect(find.text('最近会话'), findsOneWidget);
  });

  testWidgets(
    'voice dialogue fences spoken results even when HTTP precedes turn update',
    (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      const channel = MethodChannel('com.lan.rove/voice');
      final messenger = tester.binding.defaultBinaryMessenger;
      final spoken = <String>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'capabilities') return 'harmony';
        if (call.method == 'finish') return {'text': '说一句'};
        if (call.method == 'speak') spoken.add(call.arguments['text']);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final transport = _VoiceTransport();
      final c = controller(transport);
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.tap(find.byTooltip('语音输入'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('对话朗读'));
      await tester.tap(find.text('结束录音'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('插入草稿'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('退出语音对话'), findsOneWidget);
      expect(transport.submitted, isEmpty);
      await tester.tap(find.byTooltip('发送'));
      await tester.pumpAndSettle();
      expect(transport.submitted, hasLength(1));
      c.task!['turn_id'] = 'now';
      for (final turn in ['old', 'now', 'now']) {
        c.notifications.insert(0, {
          'id': turn,
          'kind': 'completed',
          'task_id': 'thread',
          'runtime_epoch': 'epoch',
        });
        c.noticeRead(turn);
        await tester.pumpAndSettle();
        expect(spoken, turn == 'old' ? isEmpty : ['这轮的结果']);
      }
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    },
  );
  test('speech preserves selection, Unicode limits and technical tokens', () {
    const old = TextEditingValue(
      text: '前后',
      selection: TextSelection.collapsed(offset: 1),
    );
    expect(insertSpeech(old, '补', 9).text, '前补后');
    expect(() => insertSpeech(old, '补', 8), throwsStateError);
    expect(
      () => insertSpeech(
        old.copyWith(composing: const TextRange(start: 0, end: 1)),
        '补',
        9,
      ),
      throwsStateError,
    );
    expect(
      mergeTerms('看 git hub 和 flutter', '看 GitHub 和 flutter'),
      '看 GitHub 和 Flutter',
    );
    expect(mergeTerms('参数 12', '参数 21'), isNull);
    expect(mergeTerms('/tmp/rust', '/tmp/Rust'), isNull);
    expect(() => voiceWav(Uint8List(1920002)), throwsFormatException);
    expect(() => voiceWav(Uint8List(3)), throwsFormatException);
  });

  for (final fail in [false, true]) {
    testWidgets(
      'voice enhancement retains local draft without sending, failure=$fail',
      (tester) async {
        tester.view.physicalSize = const Size(340, 740);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        const voice = MethodChannel('com.lan.rove/voice');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(
          voice,
          (call) async => switch (call.method) {
            'capabilities' => 'harmony',
            'finish' => {'text': '修复本机', 'pcm': Uint8List(640)},
            _ => null,
          },
        );
        addTearDown(() => messenger.setMockMethodCallHandler(voice, null));
        final transport = _VoiceTransport()..fail = fail;
        final c = controller(transport);
        await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
        await tester.enterText(find.byType(TextField).last, '先');
        await tester.pump();
        await tester.tap(find.byTooltip('语音输入'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('结束录音'));
        await tester.pumpAndSettle();
        expect(transport.uploads, 0);
        await tester.tap(find.text('上传电脑增强'));
        await tester.pumpAndSettle();
        expect(transport.uploads, 1);
        if (!fail) {
          await tester.tap(find.text('电脑'));
          await tester.pumpAndSettle();
        } else {
          expect(find.textContaining('增强失败'), findsOneWidget);
        }
        await tester.tap(find.text('插入草稿'));
        await tester.pumpAndSettle();
        expect(
          c.drafts['thread']!.last['text'],
          fail ? '先修复本机' : '先修复 Flutter',
        );
        expect(c.sending, false);
        await tester.pumpWidget(const SizedBox());
        c.dispose();
      },
    );
  }
  testWidgets('Rove shows requested class and refreshes the OS banner switch', (
    tester,
  ) async {
    const channel = MethodChannel('com.lan.rove/platform');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    bool? banner = false;
    var settingsOpened = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'notificationPresentation':
          return {if (banner != null) 'banner': banner, 'sound': true};
        case 'openNotificationSettings':
          settingsOpened++;
          banner = settingsOpened == 1 ? true : null;
          return null;
        case 'registerPush':
          return 'fixture';
        case 'notificationEnabled':
          return true;
        case 'localAlerts':
        case 'toolSheets':
          return false;
        case 'consumeLaunchRequest':
          return null;
        default:
          fail('Unexpected method: ${call.method}');
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final c = controller(_PushTransport())
      ..selected = null
      ..task = null;
    await tester.pumpWidget(
      MaterialApp(
        home: LiveHome(controller: c, onToggleTheme: () {}),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('电脑'));
    await tester.pumpAndSettle();
    final settings = find.text('系统通知与铃声');
    await tester.drag(find.byType(ListView).last, const Offset(0, -500));
    await tester.pumpAndSettle();
    expect(find.textContaining('请求类别：工作事项'), findsOneWidget);
    expect(find.text('铃声已开启 · 横幅已关闭'), findsOneWidget);
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(find.text('铃声已开启 · 横幅已开启'), findsOneWidget);
    await tester.tap(settings);
    await tester.pumpAndSettle();
    expect(find.text('铃声已开启'), findsOneWidget);
    expect(settingsOpened, 2);
  });

  testWidgets(
    'online alerts respect mute, cancellation, reads and Push Kit ownership',
    (tester) async {
      const channel = MethodChannel('com.lan.rove/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <Map>[];
      bool pushSupported = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'notificationPresentation':
            return {'pushSupported': pushSupported, 'sound': false};
          case 'localNotice':
            calls.add(call.arguments as Map);
            return null;
          case 'registerPush':
            return 'fixture';
          case 'localAlerts':
          case 'notificationEnabled':
            return true;
          case 'toolSheets':
            return false;
          case 'consumeLaunchRequest':
            return null;
          default:
            fail('Unexpected method: ${call.method}');
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      for (final push in [false, true]) {
        pushSupported = push;
        calls.clear();
        final c = controller(_PushTransport())
          ..selected = null
          ..task = null;
        await tester.pumpWidget(
          MaterialApp(
            home: LiveHome(controller: c, onToggleTheme: () {}),
          ),
        );
        await tester.pumpAndSettle();
        final notice = {
          'route': 'a' * 32,
          'kind': 'attention',
          'status': 'open',
        };
        for (final event in [
          notice,
          {...notice, 'notify_sound': false},
          {...notice, 'read_at_ms': 1},
          {...notice, 'status': 'resolved'},
        ]) {
          c.onNotice!(event);
          await tester.pumpAndSettle();
        }
        if (push) {
          expect(calls, isEmpty);
        } else {
          expect(calls, hasLength(3));
          expect(calls[0]['sound'], true);
          expect(calls[1]['sound'], false);
          expect(calls[2]['cancel'], true);
        }
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets(
    'steady chat: expanding a tool and a later command preserve its location',
    (tester) async {
      final c = controller(_Transport());
      addTearDown(c.dispose);
      void add(Json item) {
        c.itemIds.add(item['id']);
        c.items[item['id']] = ValueNotifier<Json>(item);
      }

      add({'id': 'intro', 'kind': 'assistant', 'text': 'intro\n' * 10});
      add({
        'id': 'file',
        'kind': 'file',
        'status': 'completed',
        'changes': [
          {'path': 'test.dart', 'kind': 'update', 'diff': '+value\n' * 110},
        ],
      });
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.pumpAndSettle();
      final row = find.text('文件修改');
      final before = tester.getTopLeft(row).dy;
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(row).dy, closeTo(before, .5));
      add({
        'id': 'next',
        'kind': 'command',
        'status': 'running',
        'command': 'pwd',
      });
      c.leaveNotification();
      await tester.pumpAndSettle();
      expect(find.byType(DiffBlock), findsOneWidget);
      expect(tester.getTopLeft(row).dy, closeTo(before, .5));
      expect(tester.takeException(), isNull);
    },
  );

  Json historyRow(String id) => {
    'id': id,
    'kind': 'assistant',
    'text': id,
    'status': 'running',
  };

  Future<(_HistoryTransport, RoveController, ScrollController)> openHistory(
    WidgetTester tester,
  ) async {
    final transport = _HistoryTransport();
    final c = controller(transport);
    addTearDown(c.dispose);
    c.task!['history_cursor'] = 'page+a/1';
    for (int i = 0; i < 25; i++) {
      final id = 'live-$i';
      c.itemIds.add(id);
      c.items[id] = ValueNotifier(historyRow(id));
    }
    await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
    await tester.pumpAndSettle();
    final scroll = tester.widget<Transcript>(find.byType(Transcript)).scroll!;
    scroll.jumpTo(scroll.position.minScrollExtent);
    await tester.pumpAndSettle();
    return (transport, c, scroll);
  }

  testWidgets(
    'inline history groups across pages and expands in chronological order',
    (tester) async {
      final (transport, _, scroll) = await openHistory(tester);
      for (final id in ['later', 'earlier']) {
        await tester.tap(find.text('更早的记录'));
        await tester.pump();
        transport.requests.last.$2.complete({
          'items': [
            {
              'id': id,
              'kind': 'command',
              'command': id,
              'status': 'completed',
              'text': 'output',
            },
          ],
          'next_cursor': id,
        });
        await tester.pumpAndSettle();
        scroll.jumpTo(scroll.position.minScrollExtent);
        await tester.pumpAndSettle();
      }
      final group = find.text('执行记录 · 2 项');
      expect(group, findsOneWidget);
      expect(find.text('earlier'), findsNothing);
      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('earlier')).dy,
        lessThan(tester.getTopLeft(find.text('later')).dy),
      );
      await tester.tap(group);
      await tester.pumpAndSettle();
      expect(find.text('earlier'), findsNothing);
    },
  );

  testWidgets(
    'inline history: preserves reader position, draft, live tail and order across pages',
    (tester) async {
      final (transport, c, scroll) = await openHistory(tester);
      final editor = find.byKey(const ValueKey('chat-editor'));
      await tester.enterText(editor, '未发送的草稿');
      await tester.pumpAndSettle();
      final earlier = find.text('更早的记录');
      final live = find.byKey(const ValueKey('live-0'));
      final before = tester.getTopLeft(live).dy;
      await tester.tap(earlier);
      await tester.tap(earlier);
      await tester.pump();
      final (url, first) = transport.requests.single;
      expect(url.path, '/v1/tasks/thread/history');
      expect(url.queryParameters['cursor'], 'page+a/1');
      expect(tester.getTopLeft(live).dy, closeTo(before, .5));
      first.complete({
        'items': [
          for (int i = 0; i < 23; i++) historyRow('prior-$i'),
          historyRow('live-0'),
        ],
        'next_cursor': 'second',
      });
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(live).dy, closeTo(before, .5));
      expect(find.byType(TaskPage), findsOneWidget);
      expect(tester.widget<TextField>(editor).controller!.text, '未发送的草稿');
      expect(tester.widget<TextField>(editor).focusNode!.hasFocus, isTrue);
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('prior-22'))).dy,
        lessThan(before),
      );
      scroll.jumpTo(scroll.position.minScrollExtent);
      await tester.pumpAndSettle();
      final prior = find.byKey(const ValueKey('prior-0'));
      final y = tester.getTopLeft(prior).dy;
      await tester.tap(earlier);
      await tester.pump();
      expect(transport.requests.last.$1.queryParameters['cursor'], 'second');
      transport.requests.last.$2.complete({
        'items': [historyRow('oldest'), historyRow('prior-0')],
      });
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(prior).dy, closeTo(y, .5));
      c.itemIds.add('new-tail');
      c.items['new-tail'] = ValueNotifier(historyRow('new-tail'));
      c.leaveNotification();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(prior).dy, closeTo(y, .5));
      scroll.jumpTo(scroll.position.minScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('已到最早记录'), findsOneWidget);
      expect(find.text('更早的记录'), findsNothing);
      expect(c.itemIds, hasLength(26));
      await tester.tap(find.text('最新输出'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('new-tail')), findsOneWidget);
    },
  );

  testWidgets(
    'inline history: file changes expand in place above live messages',
    (tester) async {
      final (transport, _, scroll) = await openHistory(tester);
      await tester.tap(find.text('更早的记录'));
      await tester.pump();
      transport.requests.single.$2.complete({
        'items': [
          {
            'id': 'older-file',
            'kind': 'file',
            'status': 'completed',
            'changes': [
              {
                'path': 'test.dart',
                'kind': 'update',
                'diff': '+change\n' * 100,
              },
            ],
          },
          historyRow('last-old'),
        ],
      });
      await tester.pumpAndSettle();
      scroll.jumpTo(scroll.position.minScrollExtent);
      await tester.pumpAndSettle();
      final header = find.text('文件修改');
      final before = tester.getTopLeft(header).dy;
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(find.byType(DiffBlock), findsOneWidget);
      expect(tester.getTopLeft(header).dy, closeTo(before, .5));
      await tester.tap(header);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(header).dy, closeTo(before, .5));
    },
  );

  testWidgets(
    'inline history: crossing the page window keeps the last heading and can page back',
    (tester) async {
      final (transport, _, scroll) = await openHistory(tester);
      for (int i = 0; i < 9; i++) {
        scroll.jumpTo(scroll.position.minScrollExtent);
        await tester.pumpAndSettle();
        final anchor = find.byKey(
          ValueKey(i == 0 ? 'live-0' : 'page-${i - 1}-0'),
        );
        final before = tester.getTopLeft(anchor).dy;
        await tester.tap(find.text('更早的记录'));
        await tester.pump();
        transport.requests.last.$2.complete({
          'items': [for (int j = 0; j < 12; j++) historyRow('page-$i-$j')],
          'next_cursor': 'next-$i',
        });
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(anchor).dy,
          closeTo(before, .5),
          reason: 'page $i',
        );
      }
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      await tester.tap(find.text('加载较新的记录'));
      await tester.pump();
      expect(transport.requests.last.$1.queryParameters['cursor'], 'page+a/1');
      transport.requests.last.$2.complete({
        'items': [historyRow('restored')],
      });
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('restored')), findsOneWidget);
    },
  );

  testWidgets(
    'inline history: a replacement cursor invalidates the pending page',
    (tester) async {
      final (transport, c, _) = await openHistory(tester);
      await tester.tap(find.text('更早的记录'));
      await tester.pump();
      c.task!['history_cursor'] = 'new-start';
      c.leaveNotification();
      await tester.pumpAndSettle();
      await tester.tap(find.text('更早的记录'));
      await tester.pump();
      expect(transport.requests.last.$1.queryParameters['cursor'], 'new-start');
      transport.requests.first.$2.complete({
        'items': [historyRow('stale')],
      });
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      transport.requests.last.$2.complete({
        'items': [historyRow('valid')],
      });
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('stale')), findsNothing);
      expect(find.byKey(const ValueKey('valid')), findsOneWidget);
    },
  );

  testWidgets('inline history: retry in place and ignore stale generation', (
    tester,
  ) async {
    final (transport, c, scroll) = await openHistory(tester);
    await tester.tap(find.text('更早的记录'));
    await tester.pump();
    transport.requests.single.$2.completeError(
      const ApiFailure('fixture offline'),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('fixture offline'), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(transport.requests.last.$1, transport.requests.first.$1);
    c.task!['history_generation'] = 'replacement';
    c.leaveNotification();
    await tester.pump();
    transport.requests.last.$2.complete({
      'items': [historyRow('stale')],
    });
    await tester.pumpAndSettle();
    scroll.jumpTo(scroll.position.minScrollExtent);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('stale')), findsNothing);
    expect(find.text('更早的记录'), findsOneWidget);
  });

  Future<(RoveController, ScrollController)> chat(
    WidgetTester tester, {
    int count = 24,
    String Function(int index)? text,
  }) async {
    tester.view.physicalSize = const Size(376, 810);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.view.resetViewInsets();
    });
    final c = controller(_ImageTransport());
    addTearDown(c.dispose);
    for (int i = 0; i < count; i++) {
      final id = 'row-$i';
      c.itemIds.add(id);
      c.items[id] = ValueNotifier<Json>({
        'id': id,
        'kind': 'assistant',
        'text': text?.call(i) ?? id,
        'status': 'running',
      });
    }
    await tester.pumpWidget(
      MaterialApp(
        theme: RoveTheme.build(Brightness.light),
        home: TaskPage(controller: c),
      ),
    );
    await tester.pump();
    final scroll = tester.widget<Transcript>(find.byType(Transcript)).scroll!;
    expect(scroll.position.extentAfter, lessThan(.5));
    return (c, scroll);
  }

  testWidgets(
    'steady chat: opening a long question keeps the tapped heading still',
    (tester) async {
      final (c, scroll) = await chat(tester);
      final payload = jsonEncode([
        {
          'question': 'question\n' * 22,
          'answer': 'answer',
          'questionItemId': '["request_user_input_async","call_fixture",0]',
        },
      ]);
      c.items['row-22']!.value = {
        'kind': 'user',
        'text':
            '<send_user_message_question_reply>$payload</send_user_message_question_reply>',
      };
      await tester.pump();
      final heading = find.text('你的回答');
      final top = tester.getTopLeft(heading).dy;
      await tester.tap(heading);
      await tester.pump();
      expect(tester.getTopLeft(heading).dy, closeTo(top, .5));
      expect(scroll.position.extentAfter, greaterThan(100));
      await tester.tap(heading);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(heading).dy, closeTo(top, .5));
      expect(find.text('最新输出'), findsNothing);
      c.items['row-23']!.value = {'kind': 'assistant', 'text': 'more\n' * 10};
      c.outputRevision.value++;
      await tester.pump();
      expect(scroll.position.extentAfter, lessThan(.5));
      expect(find.text('最新输出'), findsNothing);
    },
  );

  testWidgets(
    'steady chat: a mixed-height window opens at the actual last row',
    (tester) async {
      final (c, scroll) = await chat(
        tester,
        count: 128,
        text: (i) => i < 20 || i == 127 ? 'row-$i' : 'line\n' * (i ~/ 8),
      );
      expect(find.text('row-127').hitTestable(), findsOneWidget);
      scroll.jumpTo(scroll.offset - 420);
      await tester.pump();
      final offset = scroll.offset;
      c.items['row-127']!.value = {
        'kind': 'assistant',
        'status': 'completed',
        'text': '# Heading\n\n```dart\n${'print(1);\n' * 80}```',
      };
      c.outputRevision.value++;
      await tester.pump();
      expect(scroll.offset, closeTo(offset, .5));
      await tester.tap(find.text('最新输出'));
      await tester.pump();
      expect(scroll.position.extentAfter, lessThan(.5));
      expect(find.byType(CodeBlock), findsOneWidget);
    },
  );

  testWidgets(
    'steady chat: an image above the reader loads without moving the next row',
    (tester) async {
      final (c, scroll) = await chat(tester);
      scroll.jumpTo(520);
      await tester.pump();
      final first = c.itemIds.firstWhere((id) {
        final target = find.text(id);
        return target.evaluate().isNotEmpty &&
            tester.getTopLeft(target).dy > 150;
      });
      final prior = c.itemIds[c.itemIds.indexOf(first) - 2];
      final before = tester.getTopLeft(find.text(first)).dy;
      c.items[prior]!.value = {
        'kind': 'assistant',
        'status': 'completed',
        'text': '![preview](/image.png)',
      };
      await tester.pump();
      expect(tester.getTopLeft(find.text(first)).dy, closeTo(before, .5));
      await tester.pumpAndSettle();
      expect(
        (c.transport as _ImageTransport).lastRawPath,
        contains('image.png'),
      );
      expect(find.byType(AuthImage, skipOffstage: false), findsOneWidget);
      expect(tester.getTopLeft(find.text(first)).dy, closeTo(before, .5));
    },
  );

  testWidgets(
    'steady chat: nearby reader is not pulled into streaming tail or receipt',
    (tester) async {
      final (c, scroll) = await chat(tester);
      final position = scroll.position;
      scroll.jumpTo(position.maxScrollExtent - 54);
      await tester.pump();
      final reading = position.pixels;
      final top = tester.getTopLeft(find.text('row-21')).dy;
      for (int i = 0; i < 8; i++) {
        c.items['row-23']!.value = {
          'id': 'row-23',
          'kind': 'assistant',
          'status': 'running',
          'text': 'token\n' * (i + 2),
        };
        c.outputRevision.value++;
        c.leaveNotification();
        await tester.pump(const Duration(milliseconds: 33));
        expect(position.pixels, closeTo(reading, .5));
      }
      expect(find.text('最新输出'), findsOneWidget);
      await c.command('messages', data: {'text': 'test'});
      await tester.pump();
      expect(tester.getTopLeft(find.text('row-21')).dy, closeTo(top, .5));
      await tester.pump(const Duration(seconds: 4));
      expect(tester.getTopLeft(find.text('row-21')).dy, closeTo(top, .5));
      await tester.tap(find.text('最新输出'));
      await tester.pumpAndSettle();
      expect(position.extentAfter, lessThan(.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'steady chat: retain the visible row when earlier content grows and the head is trimmed',
    (tester) async {
      final (c, scroll) = await chat(tester);
      scroll.jumpTo(820);
      await tester.pumpAndSettle();
      final first = c.itemIds.firstWhere((id) {
        final target = find.text(id);
        return target.evaluate().isNotEmpty &&
            tester.getTopLeft(target).dy > 200;
      });
      final prior = c.itemIds[c.itemIds.indexOf(first) - 2];
      final before = tester.getTopLeft(find.text(first)).dy;
      c.items[prior]!.value = {
        'kind': 'assistant',
        'status': 'running',
        'text': 'loaded\n' * 5,
      };
      await tester.pump();
      expect(tester.getTopLeft(find.text(first)).dy, closeTo(before, .5));
      final removed = c.itemIds.removeAt(0);
      c.items.remove(removed)!.dispose();
      c.leaveNotification();
      await tester.pump();
      expect(tester.getTopLeft(find.text(first)).dy, closeTo(before, .5));
      c.task!['runtime_epoch'] = 'after-reconnect';
      c.leaveNotification();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text(first)).dy, closeTo(before, .5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('steady chat: keyboard resizing follows only from the bottom', (
    tester,
  ) async {
    final (c, scroll) = await chat(tester);
    for (final height in [90.0, 220.0, 310.0, 180.0, 0.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: height);
      await tester.pump();
      expect(scroll.position.extentAfter, lessThan(.5));
    }
    scroll.jumpTo(310);
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pump();
    expect(scroll.offset, closeTo(310, .5));
    c.items['row-23']!.value = {
      'kind': 'assistant',
      'text': 'new output\n' * 20,
    };
    c.outputRevision.value++;
    await tester.pump();
    expect(scroll.offset, closeTo(310, .5));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'steady chat: a hold during new output does not cause a delayed jump',
    (tester) async {
      final (c, scroll) = await chat(tester);
      final offset = scroll.offset;
      final touch = await tester.startGesture(const Offset(120, 400));
      await tester.pump();
      void grow(int count) {
        c.items['row-23']!.value = {
          'kind': 'assistant',
          'text': 'more\n' * count,
        };
        c.outputRevision.value++;
      }

      grow(8);
      await tester.pump();
      expect(scroll.offset, closeTo(offset, .5));
      await touch.up();
      await tester.pumpAndSettle();
      grow(13);
      await tester.pump();
      expect(scroll.offset, closeTo(offset, .5));
      expect(find.text('最新输出'), findsOneWidget);
      await tester.tap(find.text('最新输出'));
      await tester.pumpAndSettle();
      expect(scroll.position.extentAfter, lessThan(.5));
    },
  );

  testWidgets(
    'steady chat: relayout above a drag does not move text under the finger',
    (tester) async {
      final (c, scroll) = await chat(tester);
      scroll.jumpTo(550);
      await tester.pump();
      final touch = await tester.startGesture(const Offset(120, 400));
      await touch.moveBy(const Offset(0, 55));
      await tester.pump();
      final row = find.text('row-11');
      final top = tester.getTopLeft(row).dy;
      expect(top, greaterThan(180));
      c.items['row-6']!.value = {
        'kind': 'assistant',
        'status': 'running',
        'text': 'late text\n' * 4,
      };
      await tester.pump();
      expect(tester.getTopLeft(row).dy, closeTo(top, .5));
      await touch.moveBy(const Offset(0, 27));
      await tester.pump();
      expect(tester.getTopLeft(row).dy, closeTo(top + 27, .5));
      await touch.up();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'steady chat: one drag interrupts pending follow and only bottom resumes it',
    (tester) async {
      final (c, scroll) = await chat(tester);
      c.leaveNotification();
      final touch = await tester.startGesture(const Offset(120, 385));
      await touch.moveBy(const Offset(0, 63));
      await tester.pump();
      expect(scroll.position.extentAfter, greaterThan(5));
      final offset = scroll.offset;
      c.items['row-23']!.value = {'kind': 'assistant', 'text': 'tail\n' * 8};
      c.outputRevision.value++;
      await tester.pump();
      expect(scroll.offset, closeTo(offset, .5));
      await touch.moveBy(const Offset(0, 35));
      await tester.pump();
      expect(scroll.offset, lessThan(offset));
      await touch.up();
      await tester.pumpAndSettle();
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      c.items['row-23']!.value = {'kind': 'assistant', 'text': 'tail\n' * 22};
      c.outputRevision.value++;
      await tester.pump();
      expect(scroll.position.extentAfter, lessThan(.5));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'question replies show only the answer until the question is expanded',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(376, 810);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final c = controller(_Transport());
      const answer = '仅运行单元测试';
      const question = '测试范围\n本次需要运行哪些测试？';
      final payload = jsonEncode([
        {
          'question': question,
          'answer': answer,
          'questionItemId': jsonEncode([
            'request_user_input_async',
            'call_fixture',
            0,
          ]),
        },
      ]);
      final raw =
          '<send_user_message_question_reply>\n$payload\n</send_user_message_question_reply>';
      Widget bubble(String text, {bool content = true}) => MaterialApp(
        home: Scaffold(
          body: RichMessage(
            controller: c,
            item: {
              'kind': 'user',
              'text': text,
              'status': 'completed',
              if (content)
                'content': [
                  {'type': 'text', 'text': text},
                ],
            },
          ),
        ),
      );
      await tester.pumpWidget(bubble(raw));
      expect(find.text(answer), findsOneWidget);
      expect(find.text('你的回答'), findsOneWidget);
      expect(find.text(question), findsNothing);
      expect(find.textContaining('questionItemId'), findsNothing);
      await tester.tap(find.text('你的回答'));
      await tester.pumpAndSettle();
      expect(find.text(question), findsOneWidget);
      await tester.tap(find.text('你的回答'));
      await tester.pumpAndSettle();
      expect(find.text(question), findsNothing);
      await tester.pumpWidget(bubble(raw, content: false));
      expect(find.text(answer), findsOneWidget);
      await tester.pumpWidget(bubble('示例：$raw'));
      expect(find.text('示例：$raw'), findsOneWidget);
      await tester.pumpWidget(
        bubble(
          '<send_user_message_question_reply>invalid</send_user_message_question_reply>',
        ),
      );
      expect(find.textContaining('invalid'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    },
  );

  testWidgets('only acknowledged operation status expires', (tester) async {
    final c = controller(_ImageTransport());
    await c.command('messages', data: {'text': 'test'});
    expect(c.operationStatus, '原生端已接收');
    await tester.pump(const Duration(seconds: 3));
    expect(c.operationStatus, isNull);
    c.dispose();
    final pending = controller(
      _Transport()..completion.complete({'status': 'uncertain'}),
    );
    await pending.command('messages', data: {'text': 'test'});
    await tester.pump(const Duration(seconds: 4));
    expect(pending.operationStatus, '原生端处理结果待确认');
    pending.dispose();
  });

  test('current excludes historical, archived and disconnected rows', () {
    expect(isCurrentSession({'status': 'idle', 'origin': 'existing'}), isTrue);
    expect(isCurrentSession({'status': 'offline'}), isFalse);
    expect(isCurrentSession({'status': 'idle', 'origin': 'history'}), isFalse);
    expect(isCurrentSession({'status': 'archived'}), isFalse);
    expect(
      sessionTitle({
        'title': '12345678-1234-1234-1234-123456789012',
        'preview': '原始问题',
      }),
      '原始问题',
    );
  });

  testWidgets(
    'new session uses the selected terminal and registered workspace',
    (tester) async {
      final c = controller(_Terminals())
        ..workbench = {
          'workspaces': [
            {'id': 'project', 'name': 'Repo', 'path': '/project'},
          ],
        };
      addTearDown(c.dispose);
      Json? choice;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => TextButton(
                onPressed: () async {
                  choice = await showModalBottomSheet<Json>(
                    context: ctx,
                    isScrollControlled: true,
                    builder: (_) => NewSessionSheet(controller: c),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Codex'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Grok'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('启动 Grok 终端'));
      await tester.pumpAndSettle();
      expect(choice?['workspace_id'], 'project');
      expect(choice?['profile'], 'grok');
      expect(choice?.containsKey('model'), isFalse);
    },
  );

  testWidgets(
    'answer sheet reads a fixed turn with markdown and highlighted code',
    (tester) async {
      final c = controller(_Transport());
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: AnswerPage(
            controller: c,
            detail: {
              'task_id': 'another-thread',
              'result_title': '更早的结果',
              'answer': '**Test**\n\n~~~ts\nconst n = 20;\n~~~',
            },
          ),
        ),
      );
      expect(find.text('更早的结果'), findsOneWidget);
      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(find.byType(CodeBlock), findsOneWidget);
      expect(codeLanguage('TS'), 'typescript');
      expect(codeLanguage('ets'), 'typescript');
      expect(
        imageSource(Uri.parse('a%20b.png'), 'docs/help.md'),
        'docs/a b.png',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'preview requests an authenticated read without exporting a file',
    (tester) async {
      final transport = _Notices();
      final c = controller(transport);
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: FilePreview(
            controller: c,
            taskId: 'thread',
            path: 'Cargo.toml',
          ),
        ),
      );
      expect(transport.path, '/v1/tasks/thread/preview?path=Cargo.toml');
      transport.page.complete({'text': '[package]\nname = "test"'});
      await tester.pumpAndSettle();
      expect(find.byType(CodeBlock), findsOneWidget);
      expect(find.byTooltip('下载'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('adjacent tools collapse and retain failures in the summary', (
    tester,
  ) async {
    final c = controller(_Transport());
    addTearDown(c.dispose);
    for (final id in ['a', 'b', 'c']) {
      c.itemIds.add(id);
      c.items[id] = ValueNotifier<Json>({
        'id': id,
        'kind': id == 'c' ? 'assistant' : 'command',
        'command': 'echo $id',
        'status': 'completed',
        'exit_code': id == 'b' ? 1 : 0,
      });
    }
    final rows = messageRows(c);
    expect(rows.length, 2);
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: MessageRow(c, rows.first))),
    );
    expect(find.textContaining('1 项失败'), findsOneWidget);
    expect(find.text('echo a'), findsNothing);
    await tester.tap(find.textContaining('1 项失败'));
    await tester.pumpAndSettle();
    expect(find.text('echo a'), findsOneWidget);
  });
  testWidgets(
    'recent terminal activity requires explicit launch, retries use one id',
    (tester) async {
      final transport = _Terminals();
      final c = controller(transport)
        ..workbench = {
          'workspaces': [
            {'id': 'w', 'name': 'fixture'},
          ],
        };
      addTearDown(c.dispose);
      await tester.pumpWidget(MaterialApp(home: TerminalPage(controller: c)));
      await tester.pumpAndSettle();
      await tester.tap(find.text('最近的助手会话'));
      await tester.pumpAndSettle();
      expect(find.textContaining('invalid'), findsNothing);
      await tester.tap(find.text('Claude Code · 12345678'));
      await tester.pumpAndSettle();
      expect(find.text('接入后台'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Grok · 87654321'));
      await tester.pumpAndSettle();
      expect(transport.submitted, isEmpty);
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.text('恢复历史'));
        await tester.pumpAndSettle();
        expect(find.textContaining('fixture unavailable'), findsOneWidget);
      }
      expect(transport.submitted.length, 2);
      expect(transport.submitted.first, transport.submitted.last);
      expect(transport.submitted.first['native_action'], 'resume');
      expect(
        transport.submitted.first['session_id'],
        '87654321-1234-1234-1234-123456789012',
      );
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('read-only terminal never offers an engine launch', (
    tester,
  ) async {
    final transport = _Terminals();
    final c = controller(transport)..identity = {'control': false};
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: TerminalPage(controller: c)));
    await tester.pumpAndSettle();
    expect(transport.observations, 0);
    expect(find.text('启动或接回'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
  test(
    'paging deduplicates records and cannot undo reads or closed notices',
    () async {
      final t = _Notices(), c = controller(t);
      c.unreadCount = 2;
      c.noticeCursor = '55|id:1';
      c.notifications.add({
        'id': 'id:1',
        'created_at_ms': 55,
        'status': 'resolved',
      });
      final fetching = c.loadNotices(more: true);
      expect(Uri.parse(t.path!).queryParameters['cursor'], '55|id:1');
      c.noticeRead('id:1');
      t.page.complete({
        'items': [
          {'id': 'id:1', 'created_at_ms': 55, 'status': 'open'},
          {'id': 'id:2', 'created_at_ms': 53, 'status': 'open'},
        ],
        'unread_count': 2,
      });
      await fetching;
      expect(c.notifications, hasLength(2));
      expect(c.notifications.first['status'], 'resolved');
      expect(c.notifications.first['read_at_ms'], isNotNull);
      c.noticeRead('id:1');
      expect(c.unreadCount, 1);
      expect(c.noticeCursor, isNull);
      c.dispose();
    },
  );

  testWidgets('a decision on another device removes native prompt actions', (
    tester,
  ) async {
    final c = controller(_Transport());
    c.notifications.add({'id': 'permission:fixture', 'status': 'open'});
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NativePermissionDialog(
            controller: c,
            path: '/v1/permissions/permission%3Afixture',
            current: {
              'provider': 'claude',
              'tool': 'Read',
              'input': {},
              'session_id': 'fixture',
              'cwd': '/tmp',
            },
          ),
        ),
      ),
    );
    expect(find.text('仅允许本次'), findsOneWidget);
    c.notifications.first['status'] = 'resolved';
    c.noticeRead('permission:fixture');
    await tester.pump();
    expect(find.text('仅允许本次'), findsNothing);
    expect(find.text('拒绝'), findsNothing);
    expect(find.textContaining('已在其他设备处理'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('a native prompt expires while its dialog stays open', (
    tester,
  ) async {
    final c = controller(_Transport());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: NativePermissionDialog(
            controller: c,
            path: '/v1/permissions/example',
            current: {
              'provider': 'claude',
              'tool': 'Read',
              'input': {},
              'session_id': 'fixture',
              'cwd': '/tmp',
              'expires_at_ms': DateTime.now().millisecondsSinceEpoch + 1000,
            },
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('审批已到期'), findsOneWidget);
    expect(find.text('仅允许本次'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });
  test(
    'notice focuses only its current request and fences history, turn and resolution',
    () {
      final c = controller(_Transport());
      c.task!['requests'] = [
        {'id': 'other', 'status': 'open', 'turn_id': 'turn'},
        {'id': 'request', 'status': 'open', 'turn_id': 'turn'},
      ];
      final notice = {
        'task_id': 'thread',
        'request_id': 'request',
        'status': 'open',
        'runtime_epoch': 'epoch',
        'history_generation': 'g',
        'turn_id': 'turn',
      };
      c.launch = c.linkFor(notice);
      expect(c.visibleRequests.single['id'], 'request');
      for (final change in [
        {'turn_id': 'old'},
        {'history_generation': 'previous'},
        {'status': 'resolved'},
      ]) {
        c.launch = c.linkFor({...notice, ...change});
        expect(c.visibleRequests, isEmpty);
      }
      c.leaveNotification();
      expect(c.visibleRequests, hasLength(2));
      c.dispose();
    },
  );
  for (final grouped in [false, true]) {
    testWidgets(
      'tool bar pins in the chat viewport and closes in place (grouped: $grouped)',
      (tester) async {
        final c = controller(_Transport());
        final scroll = ScrollController();
        addTearDown(c.dispose);
        addTearDown(scroll.dispose);
        void add(Json item) {
          c.items[item['id']] = ValueNotifier<Json>(item);
          c.itemIds.add(item['id']);
        }

        add({'id': 'start', 'kind': 'user', 'text': 'start'});
        if (grouped)
          add({
            'id': 'step',
            'kind': 'command',
            'command': 'pwd',
            'status': 'completed',
          });
        add({
          'id': 'edit',
          'kind': 'file',
          'status': 'completed',
          'changes': [
            {
              'path': 'test.dart',
              'kind': 'update',
              'diff': List.generate(
                220,
                (i) => '+final value = $i;',
              ).join('\n'),
            },
          ],
        });
        add({'id': 'end', 'kind': 'assistant', 'text': 'next\n' * 45});
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                height: 390,
                width: 376,
                child: Transcript(controller: c, scroll: scroll),
              ),
            ),
          ),
        );
        if (grouped) {
          await tester.tap(find.textContaining('执行记录'));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('文件修改'));
        await tester.pumpAndSettle();
        expect(find.byType(BottomSheet), findsNothing);
        expect(find.byType(DiffBlock), findsOneWidget);
        scroll.jumpTo(300);
        await tester.pumpAndSettle();
        final pinned = tester.getTopLeft(find.text('文件修改')).dy;
        expect(pinned, inInclusiveRange(0, 110));
        if (grouped)
          expect(
            pinned,
            greaterThan(tester.getBottomLeft(find.textContaining('执行记录')).dy),
          );
        scroll.jumpTo(410);
        await tester.pumpAndSettle();
        expect(tester.getTopLeft(find.text('文件修改')).dy, closeTo(pinned, 1));
        await tester.tap(find.text('文件修改'));
        await tester.pumpAndSettle();
        expect(find.byType(DiffBlock), findsNothing);
        expect(find.text('文件修改').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  testWidgets('long diff keeps a dismiss action above the last line', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final c = controller(_Transport());
    await tester.pumpWidget(
      MaterialApp(
        theme: RoveTheme.build(Brightness.light),
        home: Scaffold(
          body: RichMessage(
            controller: c,
            item: {
              'id': 'patch',
              'kind': 'file',
              'status': 'completed',
              'changes': [
                {
                  'path': 'fixture.js',
                  'kind': 'update',
                  'diff': List.generate(
                    160,
                    (i) => '+final x = $i;',
                  ).join('\n'),
                },
              ],
            },
          ),
        ),
      ),
    );
    expect(find.byType(DiffBlock), findsNothing);
    await tester.tap(find.text('文件修改'));
    await tester.pumpAndSettle();
    expect(find.byType(DiffBlock), findsOneWidget);
    final close = find.byTooltip('收起详情');
    final top = tester.getTopLeft(close);
    final list = tester.state<ScrollableState>(
      find
          .descendant(
            of: find.byType(DiffBlock),
            matching: find.byType(Scrollable),
          )
          .last,
    );
    expect(list.position.maxScrollExtent, greaterThan(0));
    list.position.jumpTo(list.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(close), top);
    await tester.tap(close);
    await tester.pumpAndSettle();
    expect(find.byType(DiffBlock), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    semantics.dispose();
  });

  test('local links resolve against a document, never a remote host', () {
    expect(localLink('file:///project/a%20b.dart:9:1'), '/project/a b.dart');
    expect(localLink('sandbox:/project/result.png'), '/project/result.png');
    expect(localLink('../asset.png#L5', path: 'docs/page.md'), 'asset.png');
    expect(localLink('https://example.org/test'), isNull);
    expect(localLink('//host/images'), isNull);
    expect(localLink('file://outside/path'), isNull);
    expect(localLink('../outside'), isNull);
  });

  test('only a matching visible terminal consumes a finished hook', () {
    final c = controller(_Transport())..viewingTerminal = () => 'pane';
    const n = {'kind': 'hook_turn_stopped', 'terminal_id': 'pane'};
    expect(c.viewingResult(n), isTrue);
    expect(c.viewingResult({...n, 'terminal_id': 'other'}), isFalse);
    expect(
      c.viewingResult({...n, 'kind': 'hook_permission_requested'}),
      isFalse,
    );
    c.dispose();
  });

  testWidgets(
    'sandbox Markdown image uses the original task and decoded path',
    (tester) async {
      final transport = _ImageTransport();
      final c = controller(transport);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => markdownContent(
                ctx,
                c,
                'source-thread',
                '![result](sandbox:/mnt/data/demo/test%20image.png)',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final request = Uri.parse(transport.lastRawPath!);
      expect(request.path, '/v1/tasks/source-thread/media');
      expect(request.queryParameters['path'], '/mnt/data/demo/test image.png');
      expect(find.byType(Image), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    },
  );

  testWidgets('Markdown image link opens the original task preview', (
    tester,
  ) async {
    final c = controller(_ImageTransport());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => markdownContent(
              ctx,
              c,
              'source-thread',
              '[查看图片](/project/docs/a.jpg#L1)',
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('查看图片', findRichText: true).first);
    await tester.pumpAndSettle();
    final preview = tester.widget<FilePreview>(find.byType(FilePreview));
    expect(preview.taskId, 'source-thread');
    expect(preview.path, '/project/docs/a.jpg');
    expect(find.byType(AuthImage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  test(
    'all-read keeps a result received while the request was in flight',
    () async {
      final transport = _Notices();
      final c = controller(transport)..unreadCount = 70;
      c.notifications.add({'id': 'old'});
      final read = c.markAllRead();
      expect(transport.path, '/v1/notifications/read-all');
      c.notifications.insert(0, {'id': 'new'});
      transport.page.complete({'count': 70});
      await read;
      expect(c.unreadCount, 1);
      expect(c.notifications.last['read_at_ms'], isNotNull);
      expect(c.notifications.first['read_at_ms'], isNull);
      c.dispose();
    },
  );

  testWidgets(
    'running session shortcuts, foreground read scope and settings follow the desktop',
    (tester) async {
      final transport = _Transport()
        ..completion.complete({'status': 'native_accepted'});
      final c = controller(transport);
      c.task!.addAll({
        'status': 'running',
        'turn_id': 'active',
        'effort': 'medium',
        'collaboration_mode': 'plan',
      });
      c.workbench = {
        'capabilities': {
          'thread_settings': true,
          'goals': true,
          'plan_mode': true,
          'steer': true,
        },
      };
      c.catalog = {
        'models': [
          {'id': 'model'},
          {
            'id': 'other',
            'efforts': [
              {'reasoningEffort': 'high'},
            ],
          },
        ],
      };
      final event = {
        'kind': 'completed',
        'status': 'completed',
        'runtime_epoch': 'epoch',
        'task_id': 'thread',
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: RoveTheme.build(Brightness.light),
          home: TaskPage(controller: c),
        ),
      );
      await tester.pumpAndSettle();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(c.viewingResult(event), isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(c.viewingResult(event), isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      expect(c.viewingResult({...event, 'runtime_epoch': 'older'}), isFalse);
      expect(
        c.viewingResult({...event, 'kind': 'attention', 'status': 'open'}),
        isFalse,
      );
      await tester.enterText(find.byType(TextField), '/mo');
      await tester.pumpAndSettle();
      await tester.tap(find.text('/model'));
      await tester.pumpAndSettle();
      expect(c.viewingResult(event), isFalse);
      expect(find.text('执行中 · 更改从下一回合生效'), findsOneWidget);
      c.task!.addAll({'model': 'other', 'effort': 'high'});
      c.noticeRead('refresh');
      await tester.pumpAndSettle();
      expect(find.text('high'), findsOneWidget);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '/default');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('发送'));
      await tester.pumpAndSettle();
      expect(transport.submitted.single['collaboration_mode'], 'default');
      expect(transport.submitted.single.containsKey('input'), isFalse);
      await tester.tap(find.byTooltip('会话模式'));
      await tester.pumpAndSettle();
      expect(find.text('Goal · 会话目标'), findsOneWidget);
      expect(find.text('沿用当前模式'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      expect(c.viewingResult(event), isFalse);
      c.dispose();
    },
  );

  test(
    'clear history retains active requests and in-flight arrivals',
    () async {
      final t = _Notices(), c = controller(t);
      addTearDown(c.dispose);
      c.notifications.addAll([
        {'id': 'old', 'status': 'completed', 'created_at_ms': 14},
        {
          'id': 'pending',
          'kind': 'native_permission',
          'status': 'open',
          'created_at_ms': 13,
        },
      ]);
      final clear = c.clearNotices('all', through: 14);
      expect(t.path, '/v1/notifications/clear');
      c.notifications.insert(0, {
        'id': 'new',
        'status': 'completed',
        'created_at_ms': 15,
      });
      t.page.complete({'count': 1, 'unread_count': 2});
      expect(await clear, 1);
      expect(c.notifications.map((n) => n['id']), ['new', 'pending']);
      expect(c.unreadCount, 2);
    },
  );

  const astra = {
    'id': 'gpt6.3-astra',
    'default': true,
    'fast_tier': 'priority',
    'default_effort': 'high',
    'efforts': [
      {'reasoningEffort': 'high'},
      {'reasoningEffort': 'persistant'},
    ],
  };
  testWidgets('Astra exposes native effort and Fast at creation', (
    tester,
  ) async {
    final c = controller(_Terminals())
      ..workbench = {
        'workspaces': [
          {'id': 'project', 'name': 'Repo', 'path': '/project'},
        ],
      }
      ..catalog = {
        'models': [
          astra,
          {'id': 'basic'},
        ],
      };
    addTearDown(c.dispose);
    Json? choice;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () async {
                choice = await showModalBottomSheet<Json>(
                  context: ctx,
                  isScrollControlled: true,
                  builder: (_) => NewSessionSheet(controller: c),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    for (final label in [
      'open',
      '模型',
      'gpt6.3-astra',
      '推理强度',
      'persistant',
      'Fast',
      '创建会话',
    ]) {
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }
    expect(choice, {
      'workspace_id': 'project',
      'model': 'gpt6.3-astra',
      'effort': 'persistant',
      'fast': true,
    });
    for (final label in ['open', 'Fast', '模型', 'basic']) {
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }
    expect(find.text('Fast'), findsNothing);
    await tester.tap(find.text('创建会话'));
    await tester.pumpAndSettle();
    expect(choice, {'workspace_id': 'project', 'model': 'basic'});
  });

  testWidgets('Astra can disable Fast without changing the shared model', (
    tester,
  ) async {
    final transport = _Transport()
      ..completion.complete({'status': 'native_accepted'});
    final c = controller(transport)
      ..catalog = {
        'models': [astra],
      }
      ..workbench = {
        'capabilities': {'thread_settings': true},
      };
    c.task!.addAll({
      'model': 'gpt6.3-astra',
      'service_tier': 'priority',
      'effort': 'high',
    });
    await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
    await tester.pumpAndSettle();
    expect(find.textContaining('high · Fast'), findsOneWidget);
    await tester.tap(find.byTooltip('模型与推理设置'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isTrue,
    );
    for (final label in ['Fast', '推理强度', 'persistant', '完成']) {
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
    }
    expect(transport.lastCommand, endsWith('/manage/settings'));
    expect(transport.submitted.single['fast'], false);
    expect(transport.submitted.single['effort'], 'persistant');
    expect(transport.submitted.single.containsKey('model'), isFalse);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('Plan and model settings reach the next message', (tester) async {
    final transport = _Transport()
      ..completion.complete({'status': 'native_accepted'});
    final c = controller(transport);
    c.workbench = {
      'capabilities': {'plan_mode': true},
    };
    c.catalog = {
      'models': [
        {
          'id': 'alternate',
          'name': 'Alternate model',
          'fast_tier': 'fast',
          'efforts': [
            {'reasoningEffort': 'high'},
          ],
        },
      ],
    };
    await tester.pumpWidget(
      MaterialApp(
        theme: RoveTheme.build(Brightness.light),
        home: TaskPage(controller: c),
      ),
    );
    await tester.tap(find.byTooltip('会话模式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Plan 规划').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('模型与推理设置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('模型'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alternate model').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('推理强度'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('high').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Fast'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'make a plan');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(transport.submitted.single['collaboration_mode'], 'plan');
    expect(transport.submitted.single['model'], 'alternate');
    expect(transport.submitted.single['effort'], 'high');
    expect(transport.submitted.single['fast'], true);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('composer: Chinese draft has a full line above the tool row', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(376, 810);
    tester.view.viewInsets = const FakeViewPadding(bottom: 334);
    addTearDown(() {
      tester.view.resetViewInsets();
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final c = controller(_Transport())
      ..workbench = {
        'capabilities': {'plan_mode': true, 'compact': true},
      };
    addTearDown(c.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: RoveTheme.build(Brightness.dark),
        home: TaskPage(controller: c),
      ),
    );
    final field = find.byKey(const ValueKey('chat-editor'));
    const draft = 'app聊天框样式不行，文字只有很小一部分如图。';
    await tester.enterText(field, draft);
    await tester.pumpAndSettle();
    final edit = tester.getRect(find.byType(EditableText));
    expect(edit.width, greaterThan(300));
    expect(
      edit.bottom,
      lessThanOrEqualTo(tester.getTopLeft(find.byTooltip('发送')).dy),
    );
    expect(find.byTooltip('Token 用量'), findsNothing);
    expect(find.byTooltip('模型与推理设置'), findsOneWidget);
    await tester.enterText(field, draft * 25);
    await tester.pumpAndSettle();
    expect(
      tester.getBottomRight(find.byTooltip('发送')).dy,
      lessThanOrEqualTo(476),
    );
    await tester.tap(find.byTooltip('收起键盘'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Token 用量'), findsNothing);
    expect(tester.widget<TextField>(field).controller!.text, draft * 25);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'composer: compact requires confirmation and sends only a fenced command',
    (tester) async {
      final t = _Transport()
        ..completion.complete({'status': 'native_accepted'});
      final c = controller(t)
        ..workbench = {
          'capabilities': {'compact': true},
        };
      addTearDown(c.dispose);
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      final editor = find.byKey(const ValueKey('chat-editor'));
      await tester.enterText(editor, '/压缩');
      await tester.pumpAndSettle();
      await tester.tap(find.text('/compact'));
      await tester.pumpAndSettle();
      expect(t.submitted, isEmpty);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.enterText(editor, '/compact');
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('发送'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      expect(t.lastCommand, '/v1/tasks/thread/manage/compact');
      expect(
        t.submitted.single.keys,
        unorderedEquals(['command_id', 'runtime_epoch', 'history_generation']),
      );
      expect(c.operationStatus, '已提交上下文压缩');
      await tester.pump(const Duration(seconds: 3));
      expect(c.operationStatus, isNull);
    },
  );

  testWidgets('composer: running thread cannot compact or submit it as text', (
    tester,
  ) async {
    final t = _Transport();
    final c = controller(t)
      ..workbench = {
        'capabilities': {'compact': true, 'steer': true},
      };
    c.task!['status'] = 'running';
    addTearDown(c.dispose);
    await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
    await tester.enterText(find.byType(TextField), '/compact');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请等本轮结束'), findsOneWidget);
    expect(find.byTooltip('停止本轮'), findsOneWidget);
    expect(t.submitted, isEmpty);
  });

  testWidgets(
    'mobile composer and model sheet preserve a draft at 200 percent text',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      final c = controller(_Transport());
      c.catalog = {
        'models': [
          {
            'id': 'model',
            'name': 'Test model',
            'efforts': [
              {'reasoningEffort': 'high'},
            ],
          },
        ],
      };
      await tester.pumpWidget(
        MaterialApp(
          theme: RoveTheme.build(Brightness.light),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: TaskPage(controller: c),
        ),
      );
      final editor = find.byWidgetPredicate(
        (widget) => widget is TextField && widget.focusNode != null,
      );
      await tester.enterText(editor, 'keep this draft');
      await tester.tap(find.byTooltip('模型与推理设置'));
      await tester.pumpAndSettle();
      expect(find.text('模型与推理'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(editor).controller!.text,
        'keep this draft',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    },
  );

  testWidgets(
    'image insertion restores the composer and preserves ordered text',
    (tester) async {
      final transport = _ImageTransport();
      final c = controller(transport);
      const channel = MethodChannel('com.lan.rove/platform');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        expect(call.method, 'pickAttachments');
        expect(call.arguments['limit'], 4);
        if (call.arguments['photosOnly'] == false) return [];
        expect(call.arguments['photosOnly'], true);
        return [
          {'name': 'red.png', 'bytes': transport.image, 'mime': 'image/png'},
        ];
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      final editor = find.byWidgetPredicate(
        (widget) => widget is TextField && widget.focusNode != null,
      );
      await tester.enterText(editor, 'before');
      await tester.tap(find.byTooltip('选择文件'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(editor).controller!.text, 'before');
      await tester.tap(find.byTooltip('选择图片'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(editor).focusNode!.hasFocus, isTrue);
      await tester.enterText(editor, 'after');
      await tester.tap(find.byTooltip('发送'));
      await tester.pumpAndSettle();
      expect(transport.submitted.single['input'], [
        {'type': 'text', 'text': 'before'},
        {'type': 'image', 'file_id': 'image'},
        {'type': 'text', 'text': 'after'},
      ]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    },
  );

  testWidgets('a late acknowledgement preserves newly edited draft', (
    tester,
  ) async {
    final transport = _Transport();
    final live = controller(transport);
    await tester.pumpWidget(MaterialApp(home: TaskPage(controller: live)));
    final editor = find.byType(TextField);
    await tester.enterText(editor, 'first message');
    await tester.pump();
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(transport.submitted.single['input'], [
      {'type': 'text', 'text': 'first message'},
    ]);
    await tester.enterText(editor, 'new draft while waiting');
    transport.completion.complete({'status': 'native_accepted'});
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(editor).controller!.text,
      'new draft while waiting',
    );
    await tester.pumpWidget(const SizedBox());
    expect(live.drafts['thread']!.last['text'], 'new draft while waiting');
    live.dispose();
  });

  testWidgets(
    'source rows retain syntax, patch line numbers and a bounded viewport',
    (tester) async {
      final text = [
        'diff --git a/main.dart b/main.dart',
        '--- a/main.dart',
        '+++ b/main.dart',
        '@@ -8,1 +9,3000 @@',
        '-final old = 0;',
        for (int i = 0; i < 3000; i++) '+final value = $i;',
      ].join('\n');
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: DiffBlock(text))),
      );
      await tester.pumpAndSettle();
      final rows = find.byWidgetPredicate(
        (w) => w is Text && w.textSpan != null,
      );
      expect(rows.evaluate().length, lessThan(30));
      expect(find.text('+3000'), findsOneWidget);
      expect(find.text('-1'), findsOneWidget);
      final line = tester
          .widgetList<Text>(rows)
          .firstWhere(
            (w) => w.textSpan!.toPlainText().contains('+final value = 0;'),
          );
      expect(line.textSpan!.toPlainText(), matches(RegExp(r'9\s+\+final')));
      bool colored(InlineSpan span) =>
          span is TextSpan &&
          ((span.toPlainText() == 'final' && span.style?.color != null) ||
              (span.children?.any(colored) ?? false));
      expect(colored(line.textSpan!), isTrue);
      final vertical = tester.state<ScrollableState>(
        find.byType(Scrollable).last,
      );
      vertical.position.jumpTo(vertical.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(
        tester
            .widgetList<Text>(rows)
            .any(
              (w) => w.textSpan!.toPlainText().contains('+final value = 2999;'),
            ),
        isTrue,
      );
      expect(rows.evaluate().length, lessThan(30));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'git command output and untagged Markdown patches use the diff view',
    (tester) async {
      final c = controller(_Transport());
      addTearDown(c.dispose);
      const diff = 'diff --git a/x b/x\n@@ -1 +1 @@\n-old\n+new';
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                RichMessage(
                  controller: c,
                  item: {
                    'kind': 'command',
                    'command': 'git diff',
                    'status': 'completed',
                    'text': diff,
                  },
                ),
                RichMessage(
                  controller: c,
                  item: {
                    'kind': 'assistant',
                    'status': 'completed',
                    'text': '```\n$diff\n```',
                  },
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.text('git diff'));
      await tester.pumpAndSettle();
      expect(find.byType(DiffBlock), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('completed Markdown is reused across unrelated rebuilds', (
    tester,
  ) async {
    final c = controller(_Transport());
    late StateSetter rebuild;
    await tester.pumpWidget(
      MaterialApp(
        home: StatefulBuilder(
          builder: (context, update) {
            rebuild = update;
            return Scaffold(
              body: RichMessage(
                controller: c,
                item: {
                  'id': 'reply',
                  'kind': 'assistant',
                  'status': 'completed',
                  'text': '**bold**\n\n```diff\n-old\n+new\n```',
                  'content': [],
                  'changes': [],
                },
              ),
            );
          },
        ),
      ),
    );
    final before = tester.widget<MarkdownBody>(find.byType(MarkdownBody));
    rebuild(() {});
    await tester.pump();
    expect(
      identical(before, tester.widget<MarkdownBody>(find.byType(MarkdownBody))),
      isTrue,
    );
    expect(find.byType(DiffBlock), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('pending requests fit above the mobile keyboard at large text', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    final c = controller(_Transport());
    c.task!['requests'] = [
      {
        'id': 'request',
        'kind': 'question',
        'status': 'open',
        'reason': 'Choose an option',
        'questions': [
          {
            'id': 'q',
            'question': 'How should this proceed?',
            'isOther': true,
            'options': [],
          },
        ],
      },
    ];
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: const TextScaler.linear(2),
            viewInsets: const EdgeInsets.only(bottom: 300),
          ),
          child: child!,
        ),
        home: TaskPage(controller: c),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('需要你回答'), findsOneWidget);
    await tester.tap(find.text('需要你回答'));
    await tester.pumpAndSettle();
    expect(tester.getBottomRight(find.text('提交回答')).dy, lessThan(544));
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '提交回答'))
          .onPressed,
      isNull,
    );
    await tester.enterText(find.byType(TextFormField), 'yes');
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '提交回答'))
          .onPressed,
      isNotNull,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets(
    'answer sheet submits the selected option without duplicate free text',
    (tester) async {
      final transport = _ImageTransport();
      final c = controller(transport);
      c.task!['requests'] = [
        {
          'kind': 'question',
          'status': 'open',
          'id': 'q1',
          'questions': [
            {
              'id': 'a',
              'question': 'Choose',
              'isOther': true,
              'options': [
                {'label': 'Continue'},
                {'label': 'Finish'},
              ],
            },
          ],
        },
      ];
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.tap(find.text('需要你回答'));
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsNothing);
      await tester.tap(find.text('其他回答'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), 'custom');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.byType(TextFormField), findsNothing);
      await tester.tap(find.text('提交回答'));
      await tester.pumpAndSettle();
      expect(transport.submitted.single['answers'], {
        'a': {
          'answers': ['Continue'],
        },
      });
      expect(transport.submitted.single.containsKey('decision'), isFalse);
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    },
  );

  testWidgets(
    'approval cannot cross a runtime boundary and permissions are scoped to this turn',
    (tester) async {
      final transport = _ImageTransport();
      final c = controller(transport);
      c.task!['requests'] = [
        {
          'kind': 'permissions',
          'id': 'p',
          'status': 'open',
          'permissions': {'network': true},
        },
      ];
      await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
      await tester.tap(find.text('允许本轮使用权限？'));
      await tester.pumpAndSettle();
      expect(find.text('仅允许本轮'), findsOneWidget);
      expect(find.text('拒绝'), findsOneWidget);
      c.task!['runtime_epoch'] = 'new';
      c.leaveNotification();
      await tester.pumpAndSettle();
      expect(find.text('仅允许本轮'), findsNothing);
      expect(find.text('请求已处理或已失效'), findsOneWidget);
      expect(transport.submitted, isEmpty);
      await tester.tap(find.byTooltip('收起请求'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('允许本轮使用权限？'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('拒绝'));
      await tester.pumpAndSettle();
      expect(transport.submitted.single['decision'], 'reject');
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    },
  );

  testWidgets('conversation menu tracks usage and distinguishes missing data', (
    tester,
  ) async {
    final c = controller(_Transport());
    c.task!['effort'] = 'high';
    await tester.pumpWidget(MaterialApp(home: TaskPage(controller: c)));
    expect(find.text('model · high'), findsOneWidget);
    await tester.tap(find.byTooltip('会话操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Token 用量'));
    await tester.pumpAndSettle();
    expect(find.text('当前会话尚未上报用量'), findsOneWidget);
    final counts = {
      'inputTokens': 50,
      'outputTokens': 10,
      'cachedInputTokens': 20,
      'reasoningOutputTokens': 7,
      'totalTokens': 60,
    };
    c.task!['token_usage'] = {
      'total': {...counts, 'totalTokens': 12345, 'inputTokens': 12335},
      'last': counts,
      'modelContextWindow': 4096,
    };
    c.leaveNotification();
    await tester.pumpAndSettle();
    expect(find.text('12.3K'), findsNothing);
    expect(find.text('12345'), findsOneWidget);
    expect(find.text('60'), findsOneWidget);
    expect(find.textContaining('4096'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  test(
    'a stale notification cannot turn an old request into a current approval',
    () async {
      final c = controller(_Transport());
      c.launch = const RequestLink(
        machineId: 'machine',
        sessionId: 'thread',
        runtimeEpoch: 'old',
        requestId: 'expired',
        revision: 1,
      );
      expect(c.launchMessage, contains('已结束或执行已变化'));
      await expectLater(
        c.openLaunch(
          const RequestLink(
            machineId: 'other',
            sessionId: 'thread',
            runtimeEpoch: 'epoch',
            requestId: 'new',
            revision: 1,
          ),
        ),
        throwsStateError,
      );
      c.dispose();
    },
  );
}
