import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show Drag;
import 'package:flutter/foundation.dart';
import '../../core/controller.dart';
import '../../core/transport.dart';
import '../../core/attachments.dart';
import '../../native/platform_bridge.dart';
import '../../native/web_alerts_stub.dart'
    if (dart.library.js_interop) '../../native/web_alerts.dart'
    as browser;
import '../../domain/view_models.dart' show RequestLink;
import '../../design/widgets.dart';
import 'task_page.dart';
import 'choices.dart';
import 'terminal_page.dart';
import 'new_session.dart';
import 'rich_content.dart';
import 'admin_page.dart';

class NativePermissionDialog extends StatefulWidget {
  const NativePermissionDialog({
    super.key,
    required this.controller,
    required this.path,
    required this.current,
  });
  final RoveController controller;
  final String path;
  final Json current;
  @override
  State<NativePermissionDialog> createState() => _NativePermissionDialogState();
}

class _NativePermissionDialogState extends State<NativePermissionDialog> {
  final _id = commandId();
  bool _sending = false, _done = false;
  bool? _choice;
  String? _status;
  Timer? _expiry;
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_checkClosed);
    final ms = widget.current['expires_at_ms'] as int?;
    if (ms != null)
      _expiry = Timer(
        DateTime.fromMillisecondsSinceEpoch(ms).difference(DateTime.now()),
        () => _closePrompt('审批已到期'),
      );
  }

  void _checkClosed() {
    if (_done || _sending) return;
    final id = Uri.decodeComponent(widget.path.split('/').last);
    if (widget.controller.notifications.any(
      (item) => item['id'] == id && item['status'] != 'open',
    )) {
      _closePrompt('该请求已在其他设备处理或已失效。');
    }
  }

  void _closePrompt(String message) {
    if (mounted && !_done && !_sending)
      setState(() {
        _done = true;
        _status = message;
      });
  }

  @override
  void dispose() {
    _expiry?.cancel();
    widget.controller.removeListener(_checkClosed);
    super.dispose();
  }

  Future<void> _respond(bool allow) async {
    if (_sending || _done) return;
    setState(() {
      _sending = true;
      _choice = allow;
    });
    try {
      await widget.controller.transport.request(
        widget.path,
        body: {'allow': allow, 'command_id': _id},
      );
      _done = true;
      _status = '电脑已接受决定，工具执行结果请查看原生终端。';
    } on ApiFailure catch (e) {
      if (e.code == 'prompt_closed') _done = true;
      _status = _done ? '该请求已过期、断开或在其他设备处理。' : e.toString();
    } catch (e) {
      _status = e.toString();
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.current;
    return AlertDialog(
      title: Text('${p["provider"]} · ${p["tool"]}'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              '${p["session_id"]}\n${p["cwd"]}\n\n${const JsonEncoder.withIndent("  ").convert(p["input"])}',
            ),
            if (_status != null) Text(_status!),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        if (widget.controller.control && !_done) ...[
          if (_choice != true)
            OutlinedButton(
              onPressed: _sending ? null : () => _respond(false),
              child: const Text('拒绝'),
            ),
          if (_choice != false)
            FilledButton(
              onPressed: _sending ? null : () => _respond(true),
              child: const Text('仅允许本次'),
            ),
        ],
      ],
    );
  }
}

bool isCurrentSession(Json task) =>
    task['origin'] != 'history' &&
    task['archived'] != true &&
    !const {'offline', 'archived'}.contains(task['status']);

String sessionTitle(Json task) {
  final title = field(task, 'title').trim();
  if (title.isNotEmpty &&
      title != task['id'] &&
      !RegExp(
        r'^[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$',
      ).hasMatch(title))
    return title;
  final preview = field(task, 'preview').trim();
  return preview.isEmpty ? '未命名会话' : preview;
}

// One pager follows the visible tab order; only a boundary changes groups.
enum _HomePage {
  live(0),
  history(0),
  archived(0),
  requests(1),
  notices(1),
  machine(2);

  const _HomePage(this.tab);
  final int tab;
  bool get isHistory => this == history || this == archived;
}

class _HistoryPage {
  List<Json> items = [];
  String? next;
  bool loading = false;
  int version = 0;
}

class _SwipeHeader extends StatefulWidget {
  const _SwipeHeader({
    required this.child,
    required this.pages,
    required this.onPage,
  });
  final Widget child;
  final PageController pages;
  final ValueChanged<_HomePage> onPage;

  @override
  State<_SwipeHeader> createState() => _SwipeHeaderState();
}

class _SwipeHeaderState extends State<_SwipeHeader> {
  double _distance = 0;
  int _start = 0;
  Drag? _drag;

  void _begin(DragStartDetails details) {
    _start = widget.pages.page!.round();
    _distance = 0;
    _drag = widget.pages.position.drag(details, () => _drag = null);
  }

  void _finish(DragEndDetails details) {
    if (_drag == null) return;
    final velocity = details.primaryVelocity ?? 0;
    if (_distance.abs() < 24 && velocity.abs() < 350) {
      _drag!.end(details);
      return;
    }
    final left = (velocity.abs() >= 350 ? velocity : _distance) < 0;
    final forward = left == (Directionality.of(context) == TextDirection.ltr);
    final next = (_start + (forward ? 1 : -1)).clamp(
      0,
      _HomePage.values.length - 1,
    );
    // Starting the snap releases the current ScrollPosition drag.
    widget.onPage(_HomePage.values[next]);
  }

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    onHorizontalDragStart: _begin,
    onHorizontalDragUpdate: (details) {
      _distance += details.delta.dx;
      _drag?.update(details);
    },
    onHorizontalDragCancel: () => _drag?.cancel(),
    onHorizontalDragEnd: _finish,
    child: widget.child,
  );
}

class LiveHome extends StatefulWidget {
  const LiveHome({
    super.key,
    required this.controller,
    required this.onToggleTheme,
  });
  final RoveController controller;
  final VoidCallback onToggleTheme;
  @override
  State<LiveHome> createState() => _LiveHomeState();
}

class _LiveHomeState extends State<LiveHome> with WidgetsBindingObserver {
  RoveController get c => widget.controller;
  final _pages = PageController(keepPage: false);
  _HomePage _active = _HomePage.live, _lastSession = _HomePage.live;
  _HomePage _settled = _HomePage.live;
  _HomePage? _lastInbox;
  int get _tab => _active.tab;
  bool _searching = false;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  String _query = '', _filter = 'all';
  final _history = <_HomePage, _HistoryPage>{};
  String? _localError;
  bool _taskOpen = false;
  static const bridge = RovePlatformBridge();
  bool _pushEnabled = false, _syncing = false;
  bool _localEnabled = false, _canLocal = false, _permission = false;
  bool? _banner, _systemSound;
  bool _pushSupported = true;
  String? _bannerError;
  bool _openingSettings = false;
  String? _alertError;
  final _queue = <String, Json>{};
  bool _publishing = false;
  bool _readingAll = false, _pushPreview = false, _previewSupported = false;
  final _reading = <String>{};
  Future<void> _mark([Json? notice]) async {
    if (_readingAll && notice == null) return;
    final id = notice?['id']?.toString();
    if (id != null && !_reading.add(id)) return;
    if (id == null) setState(() => _readingAll = true);
    try {
      if (notice != null) {
        await c.markRead(notice);
      } else {
        await c.markAllRead();
      }
    } catch (e) {
      if (mounted) setState(() => _localError = '标记已读失败：$e');
    } finally {
      _reading.remove(id);
      if (mounted && id == null) setState(() => _readingAll = false);
    }
  }

  Future<void> _reloadNotices() async {
    try {
      await c.loadNotices();
    } catch (e) {
      if (mounted) setState(() => _localError = '刷新通知失败：$e');
    }
  }

  Future<void> _clearHistory([Json? item]) async {
    if (!c.control ||
        c.clearingNotices ||
        c.fetchingNotices ||
        c.notifications.isEmpty)
      return;
    final through = c.notifications
        .map((n) => n['created_at_ms'] as int)
        .reduce((a, b) => a > b ? a : b);
    final scope = item != null
        ? 'one'
        : await pickOption(context, '清理通知', [
            option('read', '清理已读通知', icon: Icons.done_all_rounded),
            option('all', '清空历史通知', icon: Icons.delete_sweep_outlined),
          ]);
    if (!mounted || scope == null) return;
    final label = switch (scope) {
      'one' => '删除这条通知',
      'read' => '清理已读通知',
      _ => '清空历史通知',
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('$label？'),
        content: Text(
          '${scope == 'all' ? '包括未读通知。' : ''}此电脑的所有配对设备都会移除对应通知及结果副本，无法撤销。会话记录和待处理请求不受影响。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      final count = await c.clearNotices(
        scope,
        id: item?['id'] as String?,
        through: through,
      );
      if (!mounted) return;
      _queue.removeWhere(
        (_, n) =>
            RoveController.removableNotice(n) &&
            (scope == 'one'
                ? n['id'] == (item?['id'])
                : n['created_at_ms'] <= through &&
                      (scope == 'all' || n['read_at_ms'] != null)),
      );
      setState(
        () => _cleanupResult = count == 0 ? '没有可清理的通知' : '已清理 $count 条通知',
      );
      if (scope != 'one' || c.notifications.isEmpty) await _reloadNotices();
    } catch (e) {
      if (mounted) setState(() => _localError = '清理通知失败：$e');
    }
  }

  String? _cleanupResult;
  void _notice(Json notice) {
    if (c.viewingResult(notice)) {
      unawaited(_mark(notice));
      return;
    }
    final route = notice['route'];
    if (!_localEnabled || !_permission || _pushEnabled || route is! String)
      return;
    if (_queue.length >= 16 && !_queue.containsKey(route))
      _queue.remove(_queue.keys.first);
    _queue[route] = notice;
    if (!_publishing) unawaited(_drainAlerts());
  }

  Future<void> _drainAlerts() async {
    _publishing = true;
    try {
      while (mounted && _queue.isNotEmpty && _localEnabled && !_pushEnabled) {
        final route = _queue.keys.first;
        final notice = _queue.remove(route)!;
        final state = notice['status'];
        final cancel = state == 'resolved' || state == 'obsolete';
        final prefs = c.settings['notifications'] as Map?;
        if (!cancel &&
            (notice['read_at_ms'] != null ||
                prefs?[state == 'open'
                        ? 'notify_waiting'
                        : 'notify_finished'] ==
                    false))
          continue;
        final text = switch (notice['kind']) {
          'attention' || 'native_permission' => '有新的待处理请求',
          'completed' => field(notice, 'summary', '本轮已完成'),
          'failed' || 'hook_failed' => '本轮执行失败',
          'hook_permission_requested' => '原生端需要权限',
          'hook_notification' => '原生会话有新提醒',
          _ => '本轮已停止',
        };
        try {
          final sound =
              (notice['notify_sound'] ?? prefs?['notify_sound']) != false;
          if (kIsWeb) {
            if (!cancel) {
              browser.notify(
                route,
                text,
                sound: sound,
                onTap: () {
                  if (mounted) _showNotice(field(notice, 'id'));
                },
              );
            }
            continue;
          }
          await bridge.localNotice(
            (machine: field(c.identity, 'machine_id'), route: route),
            text,
            cancel: cancel,
            sound: sound,
          );
        } catch (e) {
          if (mounted && !cancel) setState(() => _alertError = e.toString());
        }
      }
    } finally {
      _publishing = false;
    }
  }

  Future<void> _setLocal(bool enable) async {
    setState(() {
      _syncing = true;
      _alertError = null;
    });
    try {
      if (kIsWeb) {
        _permission = await browser.setEnabled(enable);
        _localEnabled = enable && _permission;
        if (enable && !_permission) _alertError = '浏览器通知权限未允许';
        return;
      }
      if (enable) {
        _permission = await bridge.requestNotificationPermission();
        if (!_permission) {
          _alertError = '系统通知权限未允许';
          return;
        }
      }
      _localEnabled = await bridge.localAlerts(enabled: enable);
      await _readBanner();
      if (!enable) _queue.clear();
    } catch (e) {
      _alertError = e.toString();
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  String _pushStatus = '未启用';
  Object? _pending;
  String? _lastRoute;
  DateTime? _lastTap;
  int _opening = 0;
  Json? _newAttempt;
  Future<void> _loadDisplay() async {
    try {
      final value = await bridge.toolSheets();
      if (mounted) setState(() => c.toolSheets = value);
    } on MissingPluginException {
      // Older hosts default to inline tools.
    } catch (e) {
      if (mounted) setState(() => _localError = '读取显示设置失败：$e');
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    c.onNotice = _notice;
    if (kIsWeb) {
      _canLocal = browser.supported;
      _localEnabled = _permission = browser.enabled;
    }
    if (!kIsWeb) {
      _loadDisplay();
      bridge.listen((event) async {
        if (event == 'launchAvailable') await _consumeLaunch();
        if (event == 'pushTokenChanged') await _syncPush();
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _consumeLaunch();
        _syncPush();
      });
    }
    if (c.selected != null)
      WidgetsBinding.instance.addPostFrameCallback((_) => _open(c.selected!));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      c.resume();
      if (!kIsWeb) {
        _consumeLaunch();
        _syncPush();
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached)
      c.pause();
  }

  Future<void> _readBanner() async {
    if (!_canLocal) return;
    try {
      final presentation = await bridge.notificationPresentation();
      _banner = presentation['banner'];
      _systemSound = presentation['sound'];
      _pushSupported = presentation['pushSupported'] != false;
      _bannerError = null;
    } on PlatformException catch (e) {
      _banner = null;
      _systemSound = null;
      _bannerError = '无法读取提醒设置：${e.message ?? e.code}';
    }
  }

  Future<void> _notificationSettings() async {
    if (_openingSettings || _syncing) return;
    setState(() => _openingSettings = true);
    try {
      await bridge.openNotificationSettings();
      if (mounted) await _syncPush();
    } catch (e) {
      _bannerError = '无法打开系统设置：$e';
    } finally {
      if (mounted) setState(() => _openingSettings = false);
    }
  }

  Future<void> _syncPush({bool? enable, bool? preview}) async {
    if (_syncing || !mounted) return;
    setState(() => _syncing = true);
    try {
      if (enable == null) {
        try {
          _localEnabled = await bridge.localAlerts();
          _canLocal = true;
          _permission = await bridge.notificationEnabled();
          await _readBanner();
        } on MissingPluginException {
          _canLocal = false;
        }
      }
      if (!mounted || !_pushSupported) return;
      final info = await c.transport.request('/v1/push/device');
      if (!mounted) return;
      _previewSupported = info.containsKey('preview');
      _pushPreview = info['preview'] == true;
      _pushEnabled =
          info['configured'] == true &&
          info['paired'] == true &&
          info['enabled'] == true;
      if (info['paired'] != true) {
        _pushStatus = '需要使用设备配对登录';
        return;
      }
      if (enable == false) {
        await c.transport.request('/v1/push/device', body: {'enabled': false});
        _pushEnabled = false;
        _pushStatus = '已关闭';
        return;
      }
      if (info['configured'] != true) {
        _pushStatus = '电脑未配置华为推送服务';
        return;
      }
      if (!_pushEnabled && enable != true) {
        _pushStatus = '未启用';
        return;
      }
      if (c.transport.base.scheme != 'https' &&
          !['localhost', '127.0.0.1', '::1'].contains(c.transport.base.host))
        throw StateError('推送注册需要 HTTPS 连接');
      final allowed = enable == true
          ? await bridge.requestNotificationPermission()
          : await bridge.notificationEnabled();
      _permission = allowed;
      if (enable == true) await _readBanner();
      if (!allowed) {
        if (_pushEnabled)
          await c.transport.request(
            '/v1/push/device',
            body: {'enabled': false},
          );
        _pushEnabled = false;
        _pushStatus = '系统通知权限未允许';
        return;
      }
      final token = await bridge.registerPush();
      await c.transport.request(
        '/v1/push/device',
        body: {
          'enabled': true,
          'token': token,
          if (preview != null) 'preview': preview,
        },
      );
      if (preview != null) _pushPreview = preview;
      _pushEnabled = true;
      _pushStatus = [
        '已注册',
        if (info['test'] == true) '测试通道',
        if (info['requested_category'] == 'WORK') '请求类别：工作事项',
        if (info['requested_category'] == 'MARKETING') '请求营销类提醒',
      ].join(' · ');
    } catch (e) {
      _pushStatus = '同步失败：$e';
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _consumeLaunch() async {
    try {
      final link = await bridge.consumeLaunchRequest();
      if (link == null || !mounted) return;
      await _showNotice(link);
    } catch (e) {
      if (mounted) setState(() => _localError = e.toString());
    }
  }

  Future<void> _showNotice(Object source) async {
    if (source is PushRoute &&
        source.route == _lastRoute &&
        _lastTap != null &&
        DateTime.now().difference(_lastTap!) < const Duration(seconds: 2))
      return;
    _lastTap = DateTime.now();
    final attempt = ++_opening;
    _pending = source;
    try {
      String id;
      if (source is RequestLink) {
        await c.openLaunch(source);
        id = source.sessionId;
      } else {
        if (source is PushRoute && source.machine != c.identity['machine_id'])
          throw StateError('此通知属于另一台电脑');
        final detail = await c.transport.request(
          source is PushRoute
              ? '/v1/push/route/${source.route}'
              : '/v1/notifications/${Uri.encodeComponent(source as String)}',
        );
        if (!mounted || attempt != _opening) return;
        final noticeId = field(detail, 'id');
        id = field(detail, 'task_id');
        await c.markRead(detail);
        if (!mounted || attempt != _opening) return;
        if (detail['kind'] == 'completed' &&
            field(detail, 'answer').isNotEmpty) {
          setState(() {
            _pending = null;
            _localError = null;
          });
          if (source is PushRoute) _lastRoute = source.route;
          final open = await Navigator.push<bool>(
            context,
            MaterialPageRoute(
              builder: (_) => AnswerPage(controller: c, detail: detail),
            ),
          );
          if (!mounted || attempt != _opening || open != true) return;
        }
        if (detail['kind'] == 'native_permission') {
          final path = '/v1/permissions/${Uri.encodeComponent(noticeId)}';
          Json? current;
          if (detail['status'] == 'open') {
            try {
              current = await c.transport.request(path);
            } on ApiFailure catch (e) {
              if (e.code != 'prompt_closed') rethrow;
            }
          }
          if (!mounted || attempt != _opening) return;
          setState(() {
            _pending = null;
            _localError = null;
          });
          if (source is PushRoute) _lastRoute = source.route;
          final active = current;
          if (active == null) {
            final resolved = detail['status'] == 'resolved';
            for (final item in c.notifications) {
              if (item['id'] == noticeId)
                item['status'] = resolved ? 'resolved' : 'obsolete';
            }
            await showDialog<void>(
              context: context,
              builder: (ctx) => AlertDialog(
                title: Text(resolved ? '此审批已处理' : '此审批已失效'),
                content: Text(resolved ? '请在原生终端查看执行结果。' : '请求已过期或原生会话已断开。'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            );
            return;
          }
          await showDialog<void>(
            context: context,
            builder: (ctx) => NativePermissionDialog(
              controller: c,
              path: path,
              current: active,
            ),
          );
          return;
        }
        if (id.startsWith('hook:')) {
          final obs = detail['observation'] as Map?;
          setState(() {
            _pending = null;
            _localError = null;
          });
          if (source is PushRoute) _lastRoute = source.route;
          await showDialog<void>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(
                '${const {'claude': 'Claude Code', 'grok': 'Grok', 'codex': 'Codex'}[obs?['provider']] ?? obs?['provider'] ?? "Hook"} · 只读',
              ),
              content: SingleChildScrollView(
                child: obs == null
                    ? const Text('此观察记录已过期。')
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            const {
                                  'notification': '有新提醒',
                                  'turn_stopped': '本轮已停止',
                                  'failed': '执行失败',
                                  'permission_requested': '请在电脑上确认权限',
                                  'session_end': '会话已结束',
                                  'session_start': '会话已启动',
                                }[obs['kind']] ??
                                '会话更新',
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '最新状态 · ${_updated(obs['occurred_at_ms'])}',
                            style: Theme.of(ctx).textTheme.bodySmall,
                          ),
                          ExpansionTile(
                            tilePadding: EdgeInsets.zero,
                            title: const Text('会话详情'),
                            children: [
                              SelectableText('${obs["native_session_id"]}'),
                              if (obs['context'] is Map &&
                                  (obs['context'] as Map).isNotEmpty)
                                SelectableText(
                                  const JsonEncoder.withIndent(
                                    '  ',
                                  ).convert(obs['context']),
                                ),
                            ],
                          ),
                        ],
                      ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('关闭'),
                ),
              ],
            ),
          );
          return;
        }
        if (detail['kind'] == 'attention') {
          await c.openLaunch(c.linkFor(detail));
        } else {
          c.leaveNotification();
        }
      }
      if (!mounted || attempt != _opening) return;
      setState(() {
        _pending = null;
        _localError = null;
      });
      if (source is PushRoute) _lastRoute = source.route;
      if (!_taskOpen || c.selected != id)
        await _open(id, alreadySelected: c.selected == id && c.launch != null);
    } catch (e) {
      if (mounted && attempt == _opening)
        setState(() => _localError = '无法打开通知：$e');
    }
  }

  @override
  void dispose() {
    if (!kIsWeb) bridge.listen(null);
    _queue.clear();
    WidgetsBinding.instance.removeObserver(this);
    _pages.dispose();
    _searchFocus.dispose();
    _search.dispose();
    c.dispose();
    super.dispose();
  }

  Future<void> _open(
    String id, {
    bool archived = false,
    bool alreadySelected = false,
  }) async {
    if (_taskOpen) {
      await c.select(id, archived: archived);
      return;
    }
    try {
      if (!alreadySelected) await c.select(id, archived: archived);
      _taskOpen = true;
      if (mounted)
        await Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => TaskPage(controller: c)),
        );
      if (!c.disposed) await c.select(null);
    } catch (e) {
      if (mounted) setState(() => _localError = e.toString());
    } finally {
      _taskOpen = false;
    }
  }

  void _go(int tab, int pending) {
    _showPage(switch (tab) {
      0 => _lastSession,
      1 => _lastInbox ?? (pending > 0 ? _HomePage.requests : _HomePage.notices),
      _ => _HomePage.machine,
    });
  }

  void _showPage(_HomePage page) {
    final index = page.index;
    if ((page.tab != _tab && (_pages.page! - index).abs() > 1) ||
        MediaQuery.disableAnimationsOf(context)) {
      _pages.jumpToPage(index);
    } else {
      _pages.animateToPage(
        index,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _pageChanged(int index) {
    final page = _HomePage.values[index];
    if (_active != page) setState(() => _active = page);
  }

  // The indicator tracks pixels; only a committed page may trigger I/O.
  bool _pageSettled(ScrollEndNotification event) {
    if (event.depth != 0 || event.metrics is! PageMetrics) return false;
    final page = (event.metrics as PageMetrics).page;
    if (page == null || (page - page.round()).abs() > 0.001) return false;
    final target = _HomePage.values[page.round()];
    if (target == _settled) return false;
    final changedTab = target.tab != _settled.tab;
    if (changedTab) _searchFocus.unfocus();
    _settled = target;
    if (target.tab == 0) _lastSession = target;
    if (target.tab == 1) _lastInbox = target;
    if (changedTab && _cleanupResult != null)
      setState(() => _cleanupResult = null);
    if (target.isHistory) unawaited(_historyPage(target));
    if (changedTab && target.tab == 1) unawaited(_reloadNotices());
    return false;
  }

  Future<void> _historyPage(_HomePage source, {bool next = false}) async {
    assert(source.isHistory);
    final state = _history.putIfAbsent(source, _HistoryPage.new);
    final version = ++state.version;
    bool current() =>
        mounted && _history[source] == state && version == state.version;
    setState(() => state.loading = true);
    try {
      final uri = Uri(
        path: '/v1/workbench/history',
        queryParameters: {
          if (_query.isNotEmpty) 'search': _query,
          if (source == _HomePage.archived) 'archived': 'true',
          if (next && state.next != null) 'cursor': state.next!,
        },
      );
      final page = await c.transport.request(uri.toString());
      if (current()) {
        state.items = objects(page['items']);
        state.next =
            page['next_cursor']?.toString() ?? page['nextCursor']?.toString();
      }
    } catch (e) {
      if (current() && source == _active) _localError = e.toString();
    } finally {
      if (current()) setState(() => state.loading = false);
    }
  }

  Future<void> _create() async {
    final workspaces = objects(c.workbench['workspaces']);
    if (workspaces.isEmpty) return;
    final fields = await showModalBottomSheet<Json>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 540),
      builder: (_) => NewSessionSheet(controller: c),
    );
    if (fields == null || !mounted || !c.control) return;
    final terminal = fields.containsKey('profile');
    try {
      if (_newAttempt == null ||
          jsonEncode(_newAttempt!['settings']) != jsonEncode(fields))
        _newAttempt = {'command_id': commandId(), 'settings': fields};
      final receipt = await c.transport.request(
        terminal ? '/v1/terminals' : '/v1/tasks',
        body: {'command_id': _newAttempt!['command_id'], ...fields},
      );
      _newAttempt = null;
      if (!mounted) return;
      if (terminal) {
        await Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) =>
                TerminalPage(controller: c, initialPane: field(receipt, 'id')),
          ),
        );
        return;
      }
      await c.refresh();
      await _open(field(receipt, 'task_id'));
    } catch (e) {
      if (mounted) setState(() => _localError = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: c,
    builder: (context, _) {
      final theme = Theme.of(context), scheme = theme.colorScheme;
      final wide = MediaQuery.sizeOf(context).width >= 840;

      final pending =
          c.tasks.fold<int>(
            0,
            (n, t) => n + (t['pending_count'] as num? ?? 0).toInt(),
          ) +
          c.notifications
              .where(
                (n) =>
                    n['kind'] == 'native_permission' && n['status'] == 'open',
              )
              .length;
      void go(int tab) => _go(tab, pending);
      final badge = pending > 0 ? pending : c.unreadCount;
      final destinations = [
        const NavigationDestination(
          icon: Icon(Icons.forum_outlined),
          selectedIcon: Icon(Icons.forum_rounded),
          label: '会话',
        ),
        NavigationDestination(
          icon: Badge.count(
            count: badge,
            isLabelVisible: badge > 0,
            child: const Icon(Icons.inbox_outlined),
          ),
          selectedIcon: Badge.count(
            count: badge,
            isLabelVisible: badge > 0,
            child: const Icon(Icons.inbox_rounded),
          ),
          label: '待处理',
        ),
        const NavigationDestination(
          icon: Icon(Icons.desktop_windows_outlined),
          selectedIcon: Icon(Icons.desktop_windows_rounded),
          label: '电脑',
        ),
      ];
      return Scaffold(
        body: SafeArea(
          child: Row(
            children: [
              if (wide)
                Container(
                  width: 100,
                  color: scheme.surface,
                  child: Column(
                    children: [
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 28),
                        child: RoveMark(),
                      ),
                      Expanded(
                        child: NavigationRail(
                          backgroundColor: Colors.transparent,
                          selectedIndex: _tab,
                          onDestinationSelected: go,
                          labelType: NavigationRailLabelType.all,
                          indicatorColor: scheme.secondaryContainer,
                          selectedIconTheme: IconThemeData(
                            color: scheme.primary,
                          ),
                          selectedLabelTextStyle: TextStyle(
                            color: scheme.primary,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                          unselectedLabelTextStyle: TextStyle(
                            color: scheme.onSurfaceVariant,
                            fontSize: 13,
                          ),
                          destinations: destinations
                              .map(
                                (item) => NavigationRailDestination(
                                  icon: item.icon,
                                  selectedIcon: item.selectedIcon,
                                  label: Text(item.label),
                                ),
                              )
                              .toList(),
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(child: RovePageWidth(child: _page(_tab, pending, wide))),
            ],
          ),
        ),
        floatingActionButton: _tab == 0 && c.control && !_searching
            ? FloatingActionButton.extended(
                onPressed: c.connected ? _create : null,
                icon: const Icon(Icons.add),
                label: const Text('新建会话'),
              )
            : null,
        bottomNavigationBar: wide
            ? null
            : NavigationBar(
                animationDuration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 150),
                selectedIndex: _tab,
                onDestinationSelected: go,
                destinations: destinations,
              ),
      );
    },
  );

  Widget _page(int index, int pending, bool wide) {
    final theme = Theme.of(context);
    final inbox = _active == _HomePage.notices;
    final actions = <Widget>[
      if (index == 0) ...[
        IconButton(
          tooltip: _searching ? '收起搜索' : '搜索会话',
          icon: Icon(_searching ? Icons.close : Icons.search_rounded),
          onPressed: () {
            setState(() {
              _searching = !_searching;
              if (_searching) {
                _searchFocus.requestFocus();
              } else {
                _search.clear();
                _history.clear();
                _query = '';
              }
            });
            if (!_searching && _active.isHistory) _historyPage(_active);
          },
        ),
        IconButton(
          tooltip: '接回终端',
          icon: const Icon(Icons.terminal_rounded),
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (_) => TerminalPage(controller: c),
            ),
          ),
        ),
      ],
      if (index == 1 && inbox && c.control && c.notifications.isNotEmpty)
        IconButton(
          tooltip: '清理通知',
          icon: const Icon(Icons.delete_sweep_outlined),
          onPressed: c.clearingNotices || c.fetchingNotices || _readingAll
              ? null
              : () => _clearHistory(),
        ),
      if (index == 2)
        IconButton(
          tooltip: '切换主题',
          onPressed: widget.onToggleTheme,
          icon: const Icon(Icons.contrast_rounded),
        ),
      if (index != 0)
        IconButton(
          tooltip: '刷新',
          onPressed: () async {
            if (index == 1 && inbox) return _reloadNotices();
            try {
              await c.refresh();
            } catch (e) {
              if (mounted) setState(() => _localError = e.toString());
            }
          },
          icon: const Icon(Icons.refresh_rounded),
        ),
    ];
    final header = Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(24, wide ? 32 : 20, 12, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: index == 0 && _searching
                        ? TextField(
                            controller: _search,
                            focusNode: _searchFocus,
                            textInputAction: TextInputAction.search,
                            decoration: InputDecoration(
                              hintText: '搜索会话或项目',
                              prefixIcon: const Icon(Icons.search),
                              fillColor: Theme.of(context).colorScheme.surface,
                            ),
                            onChanged: (value) => setState(() {
                              _query = value;
                              _history.removeWhere(
                                (page, _) => page != _active,
                              );
                            }),
                            onSubmitted: (_) {
                              if (_active.isHistory) _historyPage(_active);
                            },
                          )
                        : Text(
                            ['会话', '待处理', '我的电脑'][index],
                            style: theme.textTheme.headlineLarge,
                          ),
                  ),
                  ...actions,
                ],
              ),
              if (index == 0)
                Padding(
                  padding: const EdgeInsets.only(top: 12, right: 12),
                  child: RoveSegmentedChoice<_HomePage>(
                    pages: _pages,
                    values: const {
                      _HomePage.live: '当前',
                      _HomePage.history: '历史',
                      _HomePage.archived: '归档',
                    },
                    selected: _active,
                    onChanged: _showPage,
                  ),
                ),
              if (index == 1)
                Padding(
                  padding: const EdgeInsets.only(top: 16, right: 12),
                  child: RoveSegmentedChoice<_HomePage>(
                    pages: _pages,
                    firstPage: _HomePage.requests.index,
                    values: {
                      _HomePage.requests: pending == 0 ? '请求' : '请求 · $pending',
                      _HomePage.notices: c.unreadCount == 0
                          ? '通知'
                          : '通知 · ${c.unreadCount}',
                    },
                    selected: _active,
                    onChanged: _showPage,
                  ),
                ),
            ],
          ),
        ),
        if (!c.connected || c.error != null || _localError != null)
          MaterialBanner(
            content: Text(_localError ?? c.error ?? '正在连接电脑…'),
            actions: [
              if (_pending != null)
                TextButton(
                  onPressed: () => _showNotice(_pending!),
                  child: const Text('重试通知'),
                ),
              TextButton(
                onPressed: () {
                  setState(() => _localError = null);
                  c.refresh();
                },
                child: const Text('重新连接'),
              ),
            ],
          ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) => Column(
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: constraints.maxHeight * 0.68,
            ),
            child: _SwipeHeader(
              pages: _pages,
              onPage: _showPage,
              child: SingleChildScrollView(primary: false, child: header),
            ),
          ),
          Expanded(
            child: NotificationListener<ScrollEndNotification>(
              onNotification: _pageSettled,
              child: PageView.builder(
                controller: _pages,
                onPageChanged: _pageChanged,
                itemCount: _HomePage.values.length,
                itemBuilder: (context, index) => _body(_HomePage.values[index]),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _body(_HomePage page) {
    if (page == _HomePage.machine) return _machine();
    if (page == _HomePage.requests) return _attention();
    if (page == _HomePage.notices) return _notices();
    return RefreshIndicator(
      onRefresh: () async {
        await c.refresh();
        if (mounted && page.isHistory && _active == page)
          await _historyPage(page);
      },
      child: _sessions(page),
    );
  }

  Widget _sessions(_HomePage source) {
    final history = _history[source];
    final loading = source.isHistory && (history == null || history.loading);
    final live = source == _HomePage.live;
    final list =
        (live
                ? c.tasks.where(isCurrentSession)
                : history?.items ?? const <Json>[])
            .where(
              (task) =>
                  (_query.isEmpty ||
                      '${task['title']} ${task['id']} ${task['workspace']}'
                          .toLowerCase()
                          .contains(_query.toLowerCase())) &&
                  (!live ||
                      _filter == 'all' ||
                      _filter == 'attention' &&
                          (task['pending_count'] as num? ?? 0) > 0 ||
                      _filter == 'running' &&
                          ['running', 'starting'].contains(task['status']) ||
                      _filter == 'idle' &&
                          [
                            'idle',
                            'failed',
                            'interrupted',
                          ].contains(task['status'])),
            )
            .toList();
    return CustomScrollView(
      key: PageStorageKey('sessions-${source.name}'),
      primary: false,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
          sliver: SliverToBoxAdapter(
            child: Column(
              children: [
                if (live &&
                    c.tasks.any(
                      (task) => (task['pending_count'] as num? ?? 0) > 0,
                    ))
                  Padding(
                    padding: const EdgeInsets.only(top: 12, bottom: 4),
                    child: Material(
                      color: Theme.of(context).colorScheme.secondaryContainer,
                      borderRadius: BorderRadius.circular(18),
                      child: ListTile(
                        leading: const Icon(Icons.pending_actions_rounded),
                        title: const Text('有工作需要你处理'),
                        subtitle: const Text('查看审批与待回答的问题'),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () => _showPage(_HomePage.requests),
                      ),
                    ),
                  ),

                Row(
                  children: [
                    Expanded(
                      child: Text(
                        live
                            ? '最近会话'
                            : source == _HomePage.history
                            ? '历史会话'
                            : '已归档',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    if (live)
                      PopupMenuButton<String>(
                        tooltip: '筛选会话',
                        initialValue: _filter,
                        onSelected: (v) => setState(() => _filter = v),
                        itemBuilder: (_) => [
                          for (final entry in const {
                            'all': '全部',
                            'attention': '待处理',
                            'running': '执行中',
                            'idle': '已结束',
                          }.entries)
                            PopupMenuItem(
                              value: entry.key,
                              child: Text(entry.value),
                            ),
                        ],
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minHeight: 48,
                            minWidth: 48,
                          ),
                          child: Row(
                            children: [
                              Text(
                                const {
                                  'all': '全部',
                                  'attention': '待处理',
                                  'running': '执行中',
                                  'idle': '已结束',
                                }[_filter]!,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                              const Icon(Icons.expand_more, size: 18),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (loading) const SliverToBoxAdapter(child: LinearProgressIndicator()),
        if (list.isEmpty && !loading)
          SliverFillRemaining(
            hasScrollBody: false,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                RoveIconTile(
                  live
                      ? Icons.chat_bubble_outline_rounded
                      : Icons.history_rounded,
                  size: 64,
                ),
                const SizedBox(height: 16),
                Text(
                  _query.isNotEmpty || (live && _filter != 'all')
                      ? '没有匹配的会话'
                      : live
                      ? '暂无进行中的会话'
                      : '没有会话记录',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                if (live)
                  TextButton(
                    onPressed: () => _showPage(_HomePage.history),
                    child: const Text('浏览历史会话'),
                  ),
                const SizedBox(height: 76),
              ],
            ),
          ),
        SliverList.builder(
          itemCount: list.length,
          itemBuilder: (context, index) {
            final task = list[index], status = field(task, 'status');
            final pending = (task['pending_count'] as num? ?? 0).toInt();
            final running = ['running', 'starting'].contains(status);
            final workspace = (task['workspace'] as Map?)?['name'] ?? 'Codex';
            final theme = Theme.of(context), scheme = theme.colorScheme;
            return Padding(
              key: ValueKey(task['id']),
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
              child: Material(
                color: scheme.surface,
                clipBehavior: Clip.antiAlias,
                borderRadius: BorderRadius.vertical(
                  top: Radius.circular(index == 0 ? 20 : 0),
                  bottom: Radius.circular(index == list.length - 1 ? 20 : 0),
                ),
                child: Column(
                  children: [
                    ListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      leading: RoveIconTile(
                        pending > 0
                            ? Icons.pending_actions_rounded
                            : running
                            ? Icons.equalizer_rounded
                            : Icons.chat_bubble_outline_rounded,
                        color: pending > 0
                            ? const Color(0xffbf7300)
                            : running
                            ? scheme.primary
                            : scheme.onSurfaceVariant,
                        size: 40,
                      ),
                      title: Text(
                        sessionTitle(task),
                        style: theme.textTheme.titleMedium,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          '${pending > 0 ? "$pending 项待处理" : statusLabel(status)} · $workspace · ${_updated(task["updated_at_ms"])}',
                          style: theme.textTheme.bodySmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      onTap: () => _open(
                        field(task, 'id'),
                        archived: source == _HomePage.archived,
                      ),
                    ),
                    if (index + 1 < list.length)
                      const Divider(indent: 72, endIndent: 16),
                  ],
                ),
              ),
            );
          },
        ),
        if (!live && history?.next != null)
          SliverToBoxAdapter(
            child: TextButton(
              onPressed: loading
                  ? null
                  : () => _historyPage(source, next: true),
              child: const Text('下一页'),
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 100)),
      ],
    );
  }

  Widget _attention() {
    final rows = c.tasks
        .where((task) => (task['pending_count'] as num? ?? 0) > 0)
        .toList();
    for (final item in c.notifications.where(
      (n) => n['kind'] == 'native_permission' && n['status'] == 'open',
    )) {
      rows.add({'title': '原生工具审批', 'pending_count': 1, 'notice': item['id']});
    }
    return rows.isEmpty
        ? const RoveEmptyState(
            icon: Icons.task_alt_rounded,
            title: '当前没有待处理事项',
            message: '需要审批或回答时，会显示在这里。',
          )
        : ListView.builder(
            key: const PageStorageKey('attention'),
            primary: false,
            padding: const EdgeInsets.all(20),
            itemCount: rows.length,
            itemBuilder: (context, index) => Card(
              child: ListTile(
                leading: const Icon(Icons.pending_actions),
                title: Text(field(rows[index], 'title')),
                subtitle: Text('${rows[index]['pending_count']} 项请求'),
                onTap: () => rows[index]['notice'] != null
                    ? _showNotice(rows[index]['notice'])
                    : _open(field(rows[index], 'id')),
              ),
            ),
          );
  }

  Widget _notices() => ListView.builder(
    key: const PageStorageKey('notices'),
    primary: false,
    padding: const EdgeInsets.all(20),
    itemCount: c.notifications.length + 2,
    itemBuilder: (context, position) {
      if (position == 0)
        return Column(
          children: [
            if (c.clearingNotices) const LinearProgressIndicator(),
            if (_cleanupResult != null)
              Text(
                _cleanupResult!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            if (c.unreadCount > 0)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  icon: const Icon(Icons.done_all_rounded),
                  label: const Text('全部已读'),
                  onPressed: _readingAll || c.clearingNotices
                      ? null
                      : () => _mark(),
                ),
              ),
          ],
        );
      final index = position - 1;
      if (index == c.notifications.length)
        return Column(
          children: [
            if (c.notifications.isEmpty)
              const RoveEmptyState(
                icon: Icons.notifications_none_rounded,
                title: '暂无通知',
                message: '会话进展与处理记录会出现在这里。',
              ),
            TextButton(
              onPressed: c.fetchingNotices
                  ? null
                  : () async {
                      try {
                        await c.loadNotices();
                      } catch (e) {
                        if (mounted) setState(() => _localError = e.toString());
                      }
                    },
              child: const Text('刷新通知'),
            ),
            if (c.noticeCursor != null)
              TextButton(
                onPressed: c.fetchingNotices
                    ? null
                    : () async {
                        try {
                          await c.loadNotices(more: true);
                        } catch (e) {
                          if (mounted)
                            setState(() => _localError = e.toString());
                        }
                      },
                child: const Text('加载更早通知'),
              ),
          ],
        );
      final notice = c.notifications[index];
      final task = c.tasks
          .where((t) => t['id'] == notice['task_id'])
          .firstOrNull;
      final project =
          notice['workspace_name'] ?? (task?['workspace'] as Map?)?['name'];
      final provider = notice['provider'] ?? (task == null ? null : 'codex');
      final cli =
          const {
            'codex': 'Codex',
            'claude': 'Claude',
            'grok': 'Grok',
          }[provider] ??
          provider;
      final source = [
        if (project != null) project,
        if (cli != null) cli,
      ].join(' · ');
      final title = notice['result_title'] ?? task?['title'];
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Card(
          child: ListTile(
            onLongPress: c.control && RoveController.removableNotice(notice)
                ? () => _clearHistory(notice)
                : null,
            trailing: notice['read_at_ms'] != null
                ? c.control && RoveController.removableNotice(notice)
                      ? IconButton(
                          tooltip: '删除通知',
                          icon: const Icon(Icons.delete_outline_rounded),
                          onPressed: c.clearingNotices || c.fetchingNotices
                              ? null
                              : () => _clearHistory(notice),
                        )
                      : null
                : IconButton(
                    tooltip: '标为已读',
                    icon: const Icon(Icons.done_rounded),
                    onPressed: _readingAll ? null : () => _mark(notice),
                  ),
            title: Text(
              title?.toString() ??
                  {
                    'attention': '需要你处理',
                    'completed': '本轮已完成',
                    'failed': '执行失败',
                    'interrupted': '已停止',
                    'hook_permission_requested': '原生端需要权限 · 只读',
                    'hook_notification': '原生提醒 · 只读',
                    'hook_turn_stopped': '原生回合停止 · 只读',
                    'hook_failed': '原生执行失败 · 只读',
                    'native_permission': '原生工具审批',
                  }[notice['kind']] ??
                  '会话更新',
            ),
            subtitle: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (source.isNotEmpty)
                  Text(
                    source,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                if (notice['summary'] != null || title != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Text(
                      field(notice, 'summary', switch (notice['kind']) {
                        'attention' => '有请求待处理',
                        'failed' || 'hook_failed' => '本轮执行失败',
                        'hook_notification' => '原生会话有新提醒',
                        'hook_permission_requested' => '原生会话需要权限，请在电脑上确认',
                        'hook_turn_stopped' => '原生回合已结束，未提供结果正文',
                        'completed' => '本轮已完成，未记录结果正文',
                        _ => '本轮已停止',
                      }),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ),
                Text(
                  [
                    if (notice['status'] == 'resolved') '已处理',
                    if (notice['status'] == 'obsolete') '已失效',
                    if (notice['status'] == 'open' &&
                        notice['kind'] == 'native_permission')
                      '待处理',
                    notice['read_at_ms'] == null ? '未读' : '已读',
                    if (notice['created_at_ms'] is num)
                      _updated(notice['created_at_ms']),
                  ].join(' · '),
                ),
              ],
            ),
            onTap: () => _showNotice(field(notice, 'id')),
          ),
        ),
      );
    },
  );
  Widget _machine() => ListView(
    key: const PageStorageKey('machine'),
    primary: false,
    padding: const EdgeInsets.all(20),
    children: [
      Card(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const RoveIconTile(Icons.computer_rounded, size: 56),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '已连接的电脑',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        RoveStatus(
                          c.connected ? '连接正常' : '连接中断',
                          active: c.connected,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              Text(
                c.transport.base.toString(),
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: 6),
              Text(
                'Codex ${c.workbench['version']} · ${c.control ? '此设备可操作' : '此设备仅查看'}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 24),
      Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 12),
        child: Text('工作与管理', style: Theme.of(context).textTheme.titleMedium),
      ),
      Card(
        child: Column(
          children: [
            ListTile(
              leading: const Icon(Icons.terminal),
              title: const Text('终端与其他助手'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => TerminalPage(controller: c),
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.settings_outlined),
              title: const Text('设置与诊断'),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => SettingsPage(controller: c),
                ),
              ),
            ),
            if (c.identity['admin'] == true)
              ListTile(
                leading: const Icon(Icons.devices),
                title: const Text('工作区与设备'),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => AdministrationPage(controller: c),
                  ),
                ),
              ),
          ],
        ),
      ),
      const SizedBox(height: 18),
      Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 10),
        child: Text('通知', style: Theme.of(context).textTheme.titleMedium),
      ),
      Card(
        child: Column(
          children: [
            if (_canLocal && !_pushEnabled)
              SwitchListTile(
                secondary: const Icon(Icons.notifications_outlined),
                title: Text(kIsWeb ? '浏览器通知' : '在线系统提醒'),
                subtitle: Text(
                  _alertError ??
                      (_pushEnabled
                          ? '已使用后台推送'
                          : _localEnabled && !_permission
                          ? '系统权限未允许'
                          : '仅在连接电脑时生效'),
                ),
                value: _localEnabled && _permission && !_pushEnabled,
                onChanged: _syncing || _pushEnabled ? null : _setLocal,
              ),
            if (!kIsWeb && _pushSupported)
              SwitchListTile(
                secondary: const Icon(Icons.notifications_active_outlined),
                title: const Text('本机系统推送'),
                subtitle: Text(_syncing ? '正在同步…' : _pushStatus),
                value: _pushEnabled,
                onChanged: _syncing
                    ? null
                    : (value) => _syncPush(enable: value),
              ),
            if (!kIsWeb && _canLocal)
              ListTile(
                leading: const Icon(Icons.notifications_none_rounded),
                title: const Text('系统通知与铃声'),
                subtitle: Text(
                  _bannerError ??
                      (!_permission
                          ? '系统通知已关闭'
                          : _systemSound == null && _banner == null
                          ? '在系统设置中查看提醒方式'
                          : [
                              if (_systemSound != null)
                                _systemSound! ? '铃声已开启' : '铃声已关闭',
                              if (_banner != null) _banner! ? '横幅已开启' : '横幅已关闭',
                            ].join(' · ')),
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: _openingSettings || _syncing
                    ? null
                    : _notificationSettings,
              ),
            if (!kIsWeb && _pushEnabled && _previewSupported)
              SwitchListTile(
                secondary: const Icon(Icons.short_text_rounded),
                title: const Text('推送摘要'),
                subtitle: const Text('工作区名、CLI 和简短结果会经华为推送，可能显示在锁屏上。'),
                value: _pushPreview,
                onChanged: _syncing
                    ? null
                    : (value) => _syncPush(preview: value),
              ),
          ],
        ),
      ),
      const SizedBox(height: 20),
      Card(
        child: ListTile(
          leading: const Icon(Icons.logout),
          title: const Text('断开此客户端'),
          subtitle: const Text('电脑上的 Agent 继续运行'),
          onTap: () => Navigator.pop(context),
        ),
      ),
    ],
  );
}

String _updated(Object? value) {
  if (value is! num) return '';
  final time = DateTime.fromMillisecondsSinceEpoch(value.toInt()).toLocal();
  final delta = DateTime.now().difference(time);
  if (delta.inMinutes < 1) return '刚刚';
  if (delta.inHours < 1) return '${delta.inMinutes} 分钟前';
  if (delta.inHours < 24) return '${delta.inHours} 小时前';
  return '${time.month}月${time.day}日';
}

String statusLabel(String status) =>
    {
      'idle': '本轮完成',
      'starting': '正在发送',
      'running': '执行中',
      'failed': '执行失败',
      'interrupted': '已停止',
      'offline': '历史 / 离线',
      'archived': '已归档',
    }[status] ??
    status;

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.controller});
  final RoveController controller;
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  String? _result;
  bool _savingDisplay = false;
  Json? _diagnostics;
  RoveController get c => widget.controller;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('设置与诊断')),
    body: RovePageWidth(
      maxWidth: 760,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Card(
            child: SwitchListTile(
              title: const Text('弹窗查看执行详情'),
              subtitle: Text(c.toolSheets ? '弹窗' : '会话内展开 · 标题吸顶'),
              value: c.toolSheets,
              onChanged: _savingDisplay
                  ? null
                  : (enabled) async {
                      setState(() => _savingDisplay = true);
                      try {
                        final value = kIsWeb
                            ? enabled
                            : await const RovePlatformBridge().toolSheets(
                                enabled: enabled,
                              );
                        if (mounted) setState(() => c.toolSheets = value);
                      } catch (e) {
                        if (mounted) setState(() => _result = '保存显示设置失败：$e');
                      } finally {
                        if (mounted) setState(() => _savingDisplay = false);
                      }
                    },
            ),
          ),
          const SizedBox(height: 16),
          Padding(
            padding: const EdgeInsets.only(bottom: 12, left: 4),
            child: Text('提醒偏好', style: Theme.of(context).textTheme.titleMedium),
          ),
          Card(
            child: Column(
              children: [
                for (final entry in {
                  'notify_waiting': '待处理提醒',
                  'notify_finished': '回合结束提醒',
                  if ((c.settings['notifications'] as Map?)?.containsKey(
                        'notify_sound',
                      ) ==
                      true)
                    'notify_sound': '通知声音',
                }.entries)
                  SwitchListTile(
                    title: Text(entry.value),
                    subtitle: entry.key == 'notify_sound'
                        ? const Text('此电脑连接的设备共用，实际响铃受系统设置限制')
                        : null,
                    value:
                        (c.settings['notifications'] as Map?)?[entry.key] ==
                        true,
                    onChanged: c.identity['admin'] != true
                        ? null
                        : (value) async {
                            try {
                              final preferences = Json.from(
                                c.settings['notifications'] as Map? ?? {},
                              );
                              preferences[entry.key] = value;
                              final saved = await c.transport.request(
                                '/v1/settings',
                                body: preferences,
                              );
                              c.settings.addAll(saved);
                              if (mounted) setState(() => _result = '设置已保存');
                            } catch (e) {
                              if (mounted)
                                setState(() => _result = e.toString());
                            }
                          },
                  ),
                const ListTile(
                  title: Text('后台通知'),
                  subtitle: Text('以实际平台授权与投递状态为准。页面内提醒不代表已开通系统推送。'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Padding(
            padding: const EdgeInsets.only(bottom: 12, left: 4),
            child: Text(
              '连接与应用',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.key_outlined),
                  title: const Text('删除本地已保存连接'),
                  onTap: () async {
                    try {
                      await const RovePlatformBridge().deleteDeviceCredential();
                      setState(() => _result = '本地凭据已删除；远端设备授权仍可在电脑设置中撤销。');
                    } catch (e) {
                      setState(() => _result = e.toString());
                    }
                  },
                ),
                if (c.identity['admin'] == true) ...[
                  ListTile(
                    leading: const Icon(Icons.download_outlined),
                    title: const Text('导出本机诊断'),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () async {
                      try {
                        final data = await c.transport.request(
                          '/v1/diagnostics',
                        );
                        setState(() => _diagnostics = data);
                        await saveDownload(
                          Uint8List.fromList(
                            utf8.encode(
                              const JsonEncoder.withIndent('  ').convert(data),
                            ),
                          ),
                          'rove-diagnostics.json',
                        );
                      } catch (e) {
                        setState(() => _result = e.toString());
                      }
                    },
                  ),
                  ListTile(
                    leading: const Icon(Icons.description_outlined),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    title: const Text('开源许可'),
                    onTap: () => showLicensePage(
                      context: context,
                      applicationName: 'Rove',
                      applicationVersion: '1.0.1',
                    ),
                  ),
                  ListTile(
                    leading: const Icon(Icons.history_rounded),
                    title: const Text('查看操作记录'),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: () async {
                      try {
                        final data = await c.transport.request('/v1/audit');
                        setState(() => _diagnostics = data);
                      } catch (e) {
                        setState(() => _result = e.toString());
                      }
                    },
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 20),
          if (_result != null) SelectableText(_result!),
          if (_diagnostics != null)
            SelectableText(
              const JsonEncoder.withIndent('  ').convert(_diagnostics),
            ),
        ],
      ),
    ),
  );
}
