import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'projection.dart';
import 'transport.dart';
import '../domain/view_models.dart' show RequestLink;

typedef Json = Map<String, dynamic>;
List<Json> objects(dynamic value) => (value is List ? value : const [])
    .whereType<Map>()
    .map((item) => Map<String, dynamic>.from(item))
    .toList();
String field(Json value, String key, [String fallback = '']) =>
    value[key]?.toString() ?? fallback;

class RoveController extends ChangeNotifier {
  RoveController(this.transport, this.core);
  final RoveTransport transport;
  final Projection core;
  Json workbench = {}, identity = {}, catalog = {}, settings = {};
  bool toolSheets = false;
  Json? task;
  final tasks = <Json>[];
  final notifications = <Json>[];
  String? noticeCursor;
  bool fetchingNotices = false;
  bool clearingNotices = false;
  int unreadCount = 0;
  int _noticeVersion = 0;
  void Function(Json notice)? onNotice;
  bool Function()? viewingLatest;
  String? Function()? viewingTerminal;
  bool viewingResult(Json n) {
    if (n['read_at_ms'] != null || !connected) return false;
    if (n['terminal_id'] != null &&
        const {'hook_turn_stopped', 'hook_failed'}.contains(n['kind'])) {
      return viewingTerminal?.call() == n['terminal_id'];
    }
    return const {'completed', 'failed', 'interrupted'}.contains(n['kind']) &&
        n['status'] == n['kind'] &&
        live &&
        selected != null &&
        n['task_id'] == selected &&
        task?['id'] == selected &&
        task?['runtime_epoch'] != null &&
        n['runtime_epoch'] == task?['runtime_epoch'] &&
        viewingLatest?.call() == true;
  }

  final _reading = <String, Future<void>>{};
  Future<void> markRead(Json notice) {
    final id = field(notice, 'id');
    return _reading.putIfAbsent(
      id,
      () => _markRead(id, notice).whenComplete(() => _reading.remove(id)),
    );
  }

  Future<void> _markRead(String id, Json notice) async {
    await transport.request(
      '/v1/notifications/${Uri.encodeComponent(id)}/read',
      body: {},
    );
    if (!disposed) noticeRead(id, wasUnread: notice['read_at_ms'] == null);
  }

  static bool removableNotice(Json n) =>
      n['status'] != 'open' || n['kind'] == 'hook_notification';

  Future<int> clearNotices(String scope, {String? id, int? through}) async {
    if (!control || clearingNotices || fetchingNotices)
      throw StateError('当前无法清理通知');
    final selected = notifications
        .where(
          (n) =>
              removableNotice(n) &&
              (scope == 'one'
                  ? n['id'] == id
                  : (n['created_at_ms'] as int) <= through! &&
                        (scope == 'all' || n['read_at_ms'] != null)),
        )
        .map((n) => n['id'])
        .toSet();
    clearingNotices = true;
    final version = _noticeVersion;
    notifyListeners();
    try {
      final response = await transport.request(
        '/v1/notifications/clear',
        body: {
          'scope': scope,
          if (scope == 'one') 'id': id else 'through_ms': through,
        },
      );
      final count = response['count'] as int;
      if (disposed) return count;
      notifications.removeWhere(
        (n) => selected.contains(n['id']) && removableNotice(n),
      );
      final remaining = notifications
          .where((n) => n['read_at_ms'] == null)
          .length;
      final serverUnread = response['unread_count'] as int;
      unreadCount = version != _noticeVersion && remaining > serverUnread
          ? remaining
          : serverUnread;
      _noticeVersion++;
      return count;
    } finally {
      clearingNotices = false;
      if (!disposed) notifyListeners();
    }
  }

  Future<void> markSessionResults(List<Json> pending, int through) async {
    final version = _noticeVersion;
    final ids = pending.map((n) => n['id']).toSet();
    final response = await transport.request(
      '/v1/notifications/read-session',
      body: {
        'task_id': selected,
        'runtime_epoch': task!['runtime_epoch'],
        'through_ms': through,
      },
    );
    if (disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    var changed = 0;
    for (final notice in notifications) {
      if (ids.contains(notice['id']) && notice['read_at_ms'] == null) {
        notice['read_at_ms'] = now;
        changed++;
      }
    }
    if (version == _noticeVersion) {
      unreadCount = response['unread_count'] as int;
    } else {
      unreadCount = (unreadCount - changed).clamp(0, unreadCount);
    }
    _noticeVersion++;
    notifyListeners();
  }

  Future<void> markAllRead() async {
    final ids = notifications.map((n) => n['id']).toSet();
    await transport.request('/v1/notifications/read-all', body: {});
    if (disposed) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final n in notifications) {
      if (ids.contains(n['id'])) n['read_at_ms'] ??= now;
    }
    unreadCount = notifications.where((n) => n['read_at_ms'] == null).length;
    _noticeVersion++;
    notifyListeners();
  }

  void noticeRead(String id, {bool wasUnread = false}) {
    for (final item in notifications) {
      if (item['id'] == id) {
        wasUnread = item['read_at_ms'] == null;
        item['read_at_ms'] ??= DateTime.now().millisecondsSinceEpoch;
        break;
      }
    }
    if (wasUnread && unreadCount > 0) unreadCount--;
    _noticeVersion++;
    if (!disposed) notifyListeners();
  }

  Future<void> loadNotices({bool more = false}) async {
    if (disposed ||
        clearingNotices ||
        fetchingNotices ||
        (more && noticeCursor == null))
      return;
    fetchingNotices = true;
    notifyListeners();
    final before = _noticeVersion;
    try {
      final uri = Uri(
        path: '/v1/notifications',
        queryParameters: more ? {'cursor': noticeCursor!} : null,
      );
      final page = await transport.request(uri.toString());
      if (disposed) return;
      final incoming = objects(page['items']);
      final byId = {for (final n in incoming) n['id']: n};
      for (final old in notifications) {
        final key = old['id'], fresh = byId[key];
        if (fresh == null) {
          if (more || before != _noticeVersion) byId[key] = old;
          continue;
        }
        if (old['read_at_ms'] != null)
          fresh['read_at_ms'] ??= old['read_at_ms'];
        if (old['status'] == 'resolved' || old['status'] == 'obsolete')
          fresh['status'] = old['status'];
      }
      final ordered = byId.values.toList()
        ..sort((a, b) {
          final byTime = (b['created_at_ms'] as num).compareTo(
            a['created_at_ms'] as num,
          );
          return byTime != 0
              ? byTime
              : field(a, 'id').compareTo(field(b, 'id'));
        });
      notifications
        ..clear()
        ..addAll(ordered.take(128));
      noticeCursor = notifications.length >= 128
          ? null
          : page['next_cursor'] as String?;
      if (before == _noticeVersion)
        unreadCount = page['unread_count'] as int? ?? 0;
    } finally {
      fetchingNotices = false;
      if (!disposed) notifyListeners();
    }
  }

  final drafts = <String, List<Json>>{};
  final items = <String, ValueNotifier<Json>>{};
  final List<String> itemIds = [];
  final outputRevision = ValueNotifier<int>(0);
  String? selected;
  String? error, operationStatus;
  Timer? _receiptTimer;
  bool get transientStatus => sending || _receiptTimer?.isActive == true;
  bool connected = false, loading = false, sending = false, disposed = false;
  bool archiveView = false;
  RequestLink? launch;
  List<Json> get visibleRequests {
    final link = launch;
    if (link == null) return requests;
    if (!connected ||
        task == null ||
        !live ||
        link.sessionId != selected ||
        link.machineId != identity['machine_id'] ||
        link.runtimeEpoch != task!['runtime_epoch'] ||
        link.revision != 1 ||
        (link.historyGeneration != null &&
            link.historyGeneration != task!['history_generation']))
      return [];
    return requests
        .where(
          (r) =>
              r['status'] == 'open' &&
              r['id'] == link.requestId &&
              (link.turnId == null || r['turn_id'] == link.turnId),
        )
        .toList();
  }

  void leaveNotification() {
    launch = null;
    notifyListeners();
  }

  RequestLink linkFor(Json notice) {
    return RequestLink(
      machineId: field(identity, 'machine_id'),
      sessionId: field(notice, 'task_id'),
      runtimeEpoch: field(notice, 'runtime_epoch'),
      requestId: field(notice, 'request_id'),
      historyGeneration: notice['history_generation'] as String?,
      turnId: notice['turn_id'] as String?,
      revision:
          notice['status'] == 'open' &&
              notice['request_id'] != null &&
              notice['history_generation'] != null
          ? 1
          : 0,
    );
  }

  String? get launchMessage {
    final link = launch;
    if (link == null ||
        task == null ||
        selected != link.sessionId ||
        !connected)
      return null;
    final current = visibleRequests.isNotEmpty;
    return current ? '已从电脑刷新此请求，请核对当前范围后操作。' : '此提醒对应的请求已结束或执行已变化，下面展示当前会话。';
  }

  Future<void> openLaunch(RequestLink link) async {
    if (sending) throw StateError('请等待当前操作确认后再打开通知');
    if (identity['machine_id'] != link.machineId)
      throw StateError('此通知属于另一台电脑，请先切换连接。');
    connected = false;
    launch = link;
    await select(link.sessionId, force: true);
    if (!disposed) notifyListeners();
  }

  int _generation = 0, _retries = 0;
  int _queuedFrames = 0, _queuedFrameBytes = 0;
  Timer? _retry, _paint;
  WebSocketChannel? _socket;
  StreamSubscription<dynamic>? _subscription;
  Future<void> _frames = Future.value();
  final _pendingItems = <String, Json>{};
  final _attempts = <String, ({String key, Json body})>{};
  bool get control => identity['control'] == true;
  bool capability(String key) =>
      (workbench['capabilities'] as Map?)?[key] == true;
  bool get live =>
      task != null &&
      !archiveView &&
      !['offline', 'archived'].contains(task!['status']);
  bool get running => ['running', 'starting'].contains(task?['status']);
  List<Json> get requests => objects(task?['requests']);
  Json get capabilities =>
      Map<String, dynamic>.from(workbench['capabilities'] as Map? ?? {});
  Future<void> start({String? deepLink, String? expectedMachine}) async {
    loading = true;
    notifyListeners();
    try {
      final values = await Future.wait([
        transport.request('/v1/identity'),
        transport.request('/v1/workbench'),
        transport.request('/v1/workbench/catalog'),
        transport.request('/v1/settings'),
        transport.request('/v1/notifications'),
      ]);
      identity = values[0];
      if (expectedMachine != null &&
          expectedMachine.isNotEmpty &&
          identity['machine_id'] != expectedMachine) {
        throw StateError('电脑身份与原配对不符，请核对地址并重新配对');
      }
      workbench = values[1];
      catalog = values[2];
      settings = values[3];
      tasks
        ..clear()
        ..addAll(objects(workbench['tasks']));
      notifications
        ..clear()
        ..addAll(objects(values[4]['items']));
      noticeCursor = values[4]['next_cursor'] as String?;
      unreadCount = values[4]['unread_count'] as int? ?? 0;
      selected = deepLink;
      await _selectCore();
      _connect();
    } catch (e) {
      error = e.toString();
      rethrow;
    } finally {
      loading = false;
      if (!disposed) notifyListeners();
    }
  }

  Future<void> _selectCore() =>
      core.apply({'type': 'select', 'task_id': selected}).then((_) {});
  Future<void> select(
    String? id, {
    bool archived = false,
    bool force = false,
  }) async {
    if (sending) throw StateError('请等待当前操作确认后再切换会话');
    if (!force && selected == id && connected && archived == archiveView)
      return;
    archiveView = archived;
    _receiptTimer?.cancel();
    operationStatus = null;
    if (id != launch?.sessionId) launch = null;
    _generation++;
    _retry?.cancel();
    await _subscription?.cancel();
    await _socket?.sink.close();
    _socket = null;
    await _frames.catchError((_) {});
    if (disposed) return;
    selected = id;
    task = null;
    connected = false;
    _pendingItems.clear();
    for (final value in items.values) {
      value.dispose();
    }
    items.clear();
    itemIds.clear();
    error = null;
    await _selectCore();
    if (disposed) return;
    notifyListeners();
    _connect();
  }

  void _connect() {
    if (disposed) return;
    _retry?.cancel();
    _subscription?.cancel();
    _socket?.sink.close();
    final generation = ++_generation;
    final channel = transport.socket('/v1/workbench/events');
    _socket = channel;
    channel.ready
        .then((_) {
          if (generation == _generation && !disposed)
            channel.sink.add(
              jsonEncode({'type': 'authenticate', 'token': transport.token}),
            );
        })
        .catchError((Object e) {
          _lost(generation, e);
        });
    _subscription = channel.stream.listen(
      (dynamic raw) {
        if (generation != _generation || disposed) return;
        if (raw is! String || utf8.encode(raw).length > 2 * 1024 * 1024) {
          _lost(generation, StateError('服务事件超过2 MiB'));
          return;
        }
        final size = utf8.encode(raw).length;
        if (_queuedFrames >= 64 || _queuedFrameBytes + size > 4 * 1024 * 1024) {
          _lost(generation, const ApiFailure('事件积压超过限制，正在重新同步'));
          return;
        }
        _queuedFrames++;
        _queuedFrameBytes += size;
        _frames = _frames
            .then((_) async {
              if (generation != _generation || disposed) return;
              final frame = jsonDecode(raw) as Json;
              final result = await core.apply(frame);
              if (generation != _generation || disposed) return;
              if (frame['type'] == 'authenticated')
                channel.sink.add(
                  jsonEncode({
                    'type': 'subscribe',
                    'protocol_major': 1,
                    'session_id': selected ?? '*',
                  }),
                );
              _present(result);
            })
            .catchError((Object e) {
              _lost(generation, e);
            })
            .whenComplete(() {
              _queuedFrames--;
              _queuedFrameBytes -= size;
            });
      },
      onError: (Object e) => _lost(generation, e),
      onDone: () => _lost(generation, const ApiFailure('与电脑的连接已断开')),
    );
  }

  void _lost(int generation, Object reason) {
    if (disposed || generation != _generation) return;
    _generation++;
    connected = false;
    error = reason.toString();
    core
        .apply({'type': 'transport_lost'})
        .catchError((_) => <String, dynamic>{});
    _socket?.sink.close();
    _subscription?.cancel();
    notifyListeners();
    if (_retries++ < 8)
      _retry = Timer(
        Duration(milliseconds: 500 * (1 << _retries.clamp(0, 5))),
        () async {
          if (disposed) return;
          await _selectCore();
          _connect();
        },
      );
  }

  void _summary(Json summary) {
    final index = tasks.indexWhere((item) => item['id'] == summary['id']);
    if (summary['status'] == 'archived') {
      if (index >= 0) tasks.removeAt(index);
    } else if (index >= 0) {
      tasks[index] = summary;
    } else {
      tasks.insert(0, summary);
    }
    if (tasks.length > 32) tasks.removeRange(32, tasks.length);
  }

  void _present(Json result) {
    var structureChanged = false;
    switch (result['type']) {
      case 'overview':
        tasks
          ..clear()
          ..addAll(objects(result['tasks']));
        break;
      case 'summary':
        _summary(Json.from(result['task'] as Map));
        break;
      case 'snapshot':
        task = Json.from(result['task'] as Map);
        if (result['summary'] is Map && !archiveView) {
          _summary(Json.from(result['summary'] as Map));
        }
        _pendingItems.clear();
        final old = Map<String, ValueNotifier<Json>>.from(items);
        items.clear();
        itemIds.clear();
        for (final item in objects(task!['items'])) {
          final id = field(item, 'id');
          final notifier = old.remove(id) ?? ValueNotifier(item);
          notifier.value = item;
          items[id] = notifier;
          itemIds.add(id);
        }
        for (final notifier in old.values) {
          notifier.dispose();
        }
        task!.remove('items');
        break;
      case 'patch':
        final patch = Json.from(result['patch'] as Map);
        task?['cursor'] = result['cursor'];
        task?['trimmed'] = result['trimmed'];
        if (patch['type'] == 'item') {
          final item = Json.from(patch['item'] as Map), id = field(item, 'id');
          if (items.containsKey(id) &&
              items[id]!.value['kind'] != item['kind']) {
            // The final native item can identify a streamed message as commentary.
            _pendingItems.remove(id);
            items[id]!.value = item;
            structureChanged = true;
          } else if (items.containsKey(id)) {
            _pendingItems[id] = item;
            _paint ??= Timer(const Duration(milliseconds: 33), _flush);
          } else {
            items[id] = ValueNotifier(item);
            itemIds.add(id);
            structureChanged = true;
          }
        }
        if (patch['type'] == 'state' && task != null) {
          final summary = Json.from(patch['task'] as Map);
          if (!archiveView) _summary(summary);
          task!.addAll(summary);
          for (final key in [
            'requests',
            'turn_id',
            'error',
            'goal',
            'collaboration_mode',
            'effort',
            'service_tier',
            'token_usage',
          ]) {
            task![key] = patch[key];
          }
        }
        for (final id in (result['removed'] as List? ?? [])) {
          structureChanged = true;
          _pendingItems.remove(id);
          items.remove(id)?.dispose();
          itemIds.remove(id);
        }
        break;
      case 'connection':
        connected = result['fresh'] == true;
        if (connected) {
          _retries = 0;
          error = null;
        }
        if (result['resync'] == true) {
          _lost(_generation, const ApiFailure('正在重新同步会话'));
        }
        break;
      case 'notification':
        final notice = Json.from(result['notification'] as Map);
        _noticeVersion++;
        final old = notifications
            .where((n) => n['id'] == notice['id'])
            .firstOrNull;
        notice['read_at_ms'] ??= old?['read_at_ms'];
        if (old == null && notice['read_at_ms'] == null) unreadCount++;
        notifications.removeWhere((old) => old['id'] == notice['id']);
        notifications.insert(0, notice);
        if (notifications.length > 128) notifications.removeLast();
        if (old == null || old['status'] != notice['status'])
          onNotice?.call(notice);
        break;
      case 'error':
        error = field(result, 'message');
        if (result['code'] == 'unauthorized') {
          _retries = 8;
          _lost(_generation, const ApiFailure('设备授权已失效，请重新配对'));
        } else {
          _lost(_generation, ApiFailure(error!));
        }
        break;
      case 'ignored':
      case 'authenticated':
        return;
    }
    if (result['type'] == 'patch' &&
        !structureChanged &&
        (result['patch'] as Map?)?['type'] == 'item' &&
        (result['removed'] as List? ?? []).isEmpty &&
        _pendingItems.isNotEmpty)
      return;
    notifyListeners();
  }

  void _flush() {
    _paint = null;
    for (final entry in _pendingItems.entries) {
      items[entry.key]?.value = entry.value;
    }
    _pendingItems.clear();
    if (!disposed) outputRevision.value++;
  }

  Future<Json> command(
    String operation, {
    Json data = const {},
    String? requestId,
  }) async {
    if (!control || !connected || sending) throw StateError('当前连接不可操作');
    if (operation == 'decision' &&
        launch != null &&
        !visibleRequests.any((r) => r['id'] == requestId)) {
      throw StateError('该提醒不对应当前有效请求');
    }
    final id = selected;
    if (id == null) throw StateError('请选择会话');
    sending = true;
    error = null;
    _receiptTimer?.cancel();
    operationStatus = '正在提交…';
    notifyListeners();
    try {
      final fence = await core.apply({'type': 'fence'});
      final path = switch (operation) {
        'fresh' => '/v1/tasks',
        'shared_tui' => '/v1/terminals',
        _ =>
          '/v1/tasks/${Uri.encodeComponent(id)}/${operation == 'decision' ? 'requests/${Uri.encodeComponent(requestId!)}/decisions' : operation}',
      };
      final payload = <String, dynamic>{
            if (operation != 'fresh') ...fence,
            ...data,
          },
          key = jsonEncode([id, fence, path, payload]);
      final attempt = operation == 'fresh' || operation == 'shared_tui'
          ? '$path:$id'
          : path;
      final prior = _attempts[attempt];
      final body = prior?.key == key
          ? prior!.body
          : <String, dynamic>{'command_id': commandId(), ...payload};
      _attempts[attempt] = (key: key, body: body);
      if (_attempts.length > 32) _attempts.remove(_attempts.keys.first);
      final receipt = await transport.request(path, body: body);
      if (!const {'uncertain', 'dispatching'}.contains(receipt['status'])) {
        _attempts.remove(attempt);
      }
      operationStatus = switch (receipt['status']) {
        'native_resolved' => '原生请求已处理，可能在另一端完成',
        'native_accepted' =>
          operation == 'manage/compact' ? '已提交上下文压缩' : '原生端已接收',
        'rejected' => field(receipt, 'message', '原生端已拒绝'),
        _ => '原生端处理结果待确认',
      };
      if (!disposed &&
          const {
            'native_accepted',
            'native_resolved',
          }.contains(receipt['status'])) {
        _receiptTimer = Timer(const Duration(seconds: 3), () {
          operationStatus = null;
          if (!disposed) notifyListeners();
        });
      }
      return receipt;
    } catch (e) {
      operationStatus = e.toString();
      error = e.toString();
      rethrow;
    } finally {
      sending = false;
      if (!disposed) notifyListeners();
    }
  }

  Future<void> refresh() async {
    workbench = await transport.request('/v1/workbench');
    if (disposed) return;
    tasks
      ..clear()
      ..addAll(objects(workbench['tasks']));
    if (!connected) {
      _retries = 0;
      await _selectCore();
      _connect();
    }
    if (!disposed) notifyListeners();
  }

  Future<void> pause() async {
    _generation++;
    _retry?.cancel();
    connected = false;
    final subscription = _subscription, socket = _socket;
    _subscription = null;
    _socket = null;
    await core.apply({'type': 'transport_lost'});
    await subscription?.cancel();
    await socket?.sink.close();
    if (!disposed) notifyListeners();
  }

  Future<void> resume() async {
    if (!disposed && !connected) {
      _retries = 0;
      await _selectCore();
      if (disposed) return;
      _connect();
      final generation = _generation;
      try {
        await loadNotices();
      } catch (e) {
        if (!disposed && generation == _generation) {
          error = e.toString();
          notifyListeners();
        }
      }
    }
  }

  @override
  void dispose() {
    disposed = true;
    onNotice = null;
    _generation++;
    _retry?.cancel();
    _paint?.cancel();
    _receiptTimer?.cancel();
    _subscription?.cancel();
    _socket?.sink.close();
    transport.close();
    core.close();
    for (final item in items.values) {
      item.dispose();
    }
    outputRevision.dispose();
    super.dispose();
  }
}
