import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart' show Drag;
import 'package:flutter/foundation.dart';
import '../../core/controller.dart';
import '../../core/machines.dart';
import '../../core/transport.dart';
import '../../core/attachments.dart';
import '../../native/platform_bridge.dart';
import '../../native/web_alerts_stub.dart'
    if (dart.library.js_interop) '../../native/web_alerts.dart'
    as browser;
import '../../domain/view_models.dart' show RequestLink;
import '../../design/widgets.dart';
import 'task_page.dart';
import 'machine_picker.dart';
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
    this.machineName,
  });
  final String? machineName;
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
      title: Text(
        [
          if (widget.machineName != null) widget.machineName,
          p['provider'],
          p['tool'],
        ].join(' · '),
      ),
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

typedef SessionRow = ({RoveController owner, Json data, int depth});

List<SessionRow> sessionTree(List<MachineRow> rows) {
  final present = {for (final row in rows) (row.owner, row.data['id'])};
  final children = <(RoveController, String), List<MachineRow>>{};
  final roots = <MachineRow>[];
  for (final row in rows) {
    final parent = (row.data['subagent'] as Map?)?['parent_id'];
    if (parent is String && present.contains((row.owner, parent))) {
      (children[(row.owner, parent)] ??= []).add(row);
    } else {
      roots.add(row);
    }
  }
  final visited = <(RoveController, String)>{};
  final result = <SessionRow>[];
  void visit(MachineRow row, int depth) {
    final key = (row.owner, field(row.data, 'id'));
    if (!visited.add(key)) return;
    result.add((owner: row.owner, data: row.data, depth: depth));
    for (final child in children[key] ?? const <MachineRow>[]) {
      visit(child, depth + 1);
    }
  }

  // Orphans still identify as subagents when a filter or page hides their parent.
  for (final row in roots.followedBy(rows)) {
    visit(row, row.data['subagent'] == null ? 0 : 1);
  }
  return result;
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
    this.fleet,
    this.launch,
    this.preferred,
    this.addMachine,
  });
  final MachineFleet? fleet;
  final Object? launch;
  final String? preferred;
  final Future<RoveController?> Function(BuildContext)? addMachine;
  final RoveController controller;
  final VoidCallback onToggleTheme;
  @override
  State<LiveHome> createState() => _LiveHomeState();
}

class _PushState {
  bool enabled = false, preview = false, previewSupported = false;
  bool syncing = false, refreshPending = false;
  String status = '未启用';
}

class _LiveHomeState extends State<LiveHome> with WidgetsBindingObserver {
  MachineFleet? get fleet => widget.fleet;
  late RoveController c = widget.controller;
  late bool _all =
      fleet != null &&
      (widget.preferred ?? fleet!.book.preferred) != fleet!.idOf(c);
  Iterable<RoveController> get _owners => fleet?.connected ?? [c];
  Iterable<RoveController> get _scope => _all ? _owners : [c];
  bool get _multiple => (fleet?.size ?? 1) > 1;
  String _name(RoveController owner) =>
      fleet?.name(owner) ?? MachineProfile.temporary(owner).name;
  String get _scopeKey => !_multiple
      ? ''
      : _all
      ? ':all'
      : ':${c.identity['machine_id']}';
  int get _unread => _scope.fold(0, (sum, owner) => sum + owner.unreadCount);
  final _push = <RoveController, _PushState>{};
  _PushState _state(RoveController owner) =>
      _push.putIfAbsent(owner, _PushState.new);
  bool get _pushEnabled => _state(c).enabled;
  bool get _pushPreview => _state(c).preview;
  bool get _previewSupported => _state(c).previewSupported;
  String get _pushStatus => _state(c).status;
  bool get _syncing => _localBusy || _state(c).syncing;
  List<MachineRow> _collect(
    Iterable<Json> Function(RoveController) read,
    String order,
  ) {
    final rows = [
      for (final owner in _scope)
        for (final data in read(owner)) (owner: owner, data: data),
    ];
    if (_all && _multiple) {
      rows.sort(
        (a, b) => ((b.data[order] as num?) ?? 0).compareTo(
          (a.data[order] as num?) ?? 0,
        ),
      );
    }
    return rows;
  }

  final _pages = PageController(keepPage: false);
  _HomePage _active = _HomePage.live, _lastSession = _HomePage.live;
  _HomePage _settled = _HomePage.live;
  _HomePage? _lastInbox;
  int get _tab => _active.tab;
  bool _searching = false;
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  String _query = '', _filter = 'all';
  final _history = <(_HomePage, RoveController), _HistoryPage>{};
  String? _localError;
  final _taskOpen = <RoveController, Route<void>>{};
  static const bridge = RovePlatformBridge();
  bool _localBusy = false;
  bool _localEnabled = false, _canLocal = false, _permission = false;
  bool? _banner, _systemSound;
  bool _pushSupported = true;
  String? _bannerError;
  bool _openingSettings = false;
  String? _alertError;
  final _queue = <(RoveController, String), Json>{};
  bool _publishing = false;
  bool _readingAll = false;
  final _reading = <(RoveController, String)>{};
  // Capture the initiating scope. Switching views must not redirect writes.
  Future<void> _across(
    Iterable<RoveController> owners,
    Future<void> Function(RoveController) run,
  ) async {
    final targets = owners.toList(growable: false);
    var cursor = 0;
    Object? failure;
    Future<void> worker() async {
      while (mounted && cursor < targets.length) {
        final target = targets[cursor++];
        if (target.disposed) continue;
        try {
          await run(target);
        } catch (e) {
          failure ??= e;
        }
      }
    }

    await Future.wait(
      List.generate(targets.length.clamp(0, 4), (_) => worker()),
    );
    if (failure != null) throw failure!;
  }

  Future<void> _mark([Json? notice, RoveController? machine]) async {
    final owner = machine ?? c;
    if (_readingAll && notice == null) return;
    final id = notice?['id']?.toString();
    if (id != null && !_reading.add((owner, id))) return;
    if (id == null) setState(() => _readingAll = true);
    try {
      if (notice != null) {
        await owner.markRead(notice);
      } else {
        await _across(_scope, (target) => target.markAllRead());
      }
    } catch (e) {
      if (mounted) setState(() => _localError = '标记已读失败：$e');
    } finally {
      if (id != null) _reading.remove((owner, id));
      if (mounted && id == null) setState(() => _readingAll = false);
    }
  }

  Future<void> _reloadNotices({
    bool more = false,
    RoveController? machine,
  }) async {
    try {
      await _across(
        machine == null ? _scope : [machine],
        (owner) => owner.loadNotices(more: more),
      );
    } catch (e) {
      if (mounted) setState(() => _localError = '刷新通知失败：$e');
    }
  }

  Future<void> _clearHistory([Json? item, RoveController? machine]) async {
    final c = machine ?? this.c;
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
        (key, n) =>
            key.$1 == c &&
            RoveController.removableNotice(n) &&
            (scope == 'one'
                ? n['id'] == (item?['id'])
                : n['created_at_ms'] <= through &&
                      (scope == 'all' || n['read_at_ms'] != null)),
      );
      setState(
        () => _cleanupResult = count == 0 ? '没有可清理的通知' : '已清理 $count 条通知',
      );
      if (scope != 'one' || c.notifications.isEmpty)
        await _reloadNotices(machine: c);
    } catch (e) {
      if (mounted) setState(() => _localError = '清理通知失败：$e');
    }
  }

  String? _cleanupResult;
  void _notice(RoveController c, Json notice) {
    if (c.viewingResult(notice)) {
      unawaited(_mark(notice, c));
      return;
    }
    final route = notice['route'];
    if (!_localEnabled || !_permission || _state(c).enabled || route is! String)
      return;
    if (_queue.length >= 16 && !_queue.containsKey((c, route)))
      _queue.remove(_queue.keys.first);
    _queue[(c, route)] = notice;
    if (!_publishing) unawaited(_drainAlerts());
  }

  Future<void> _drainAlerts() async {
    _publishing = true;
    try {
      while (mounted && _queue.isNotEmpty && _localEnabled) {
        final (c, route) = _queue.keys.first;
        final notice = _queue.remove((c, route))!;
        if (c.disposed || _state(c).enabled) continue;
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
            _multiple ? '${_name(c)} · $text' : text,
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
      _localBusy = true;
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
      if (mounted) setState(() => _localBusy = false);
    }
  }

  Object? _pending;
  RoveController? _pendingOwner;
  PushRoute? _lastRoute;
  DateTime? _lastTap;
  int _opening = 0;
  final _newAttempts = <RoveController, Json>{};
  String _source(RoveController owner) =>
      _multiple ? '${_name(owner)}${owner.connected ? '' : ' · 离线'} · ' : '';

  void _chooseMachine(RoveController target, {bool all = false}) {
    if (!mounted || target.disposed) return;
    setState(() {
      c = target;
      _all = all;
      _localError = _cleanupResult = null;
    });
    if (_active.isHistory) unawaited(_historyPage(_active));
    if (_active.tab == 1) unawaited(_reloadNotices());
  }

  Future<RoveController?> _pickMachine({bool targetOnly = false}) async {
    final machines = fleet;
    if (machines == null) return c;
    final action = await showModalBottomSheet<Object>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 520),
      builder: (_) => MachinePicker(
        fleet: machines,
        current: c,
        all: _all,
        targetOnly: targetOnly,
        status: (owner) {
          if (!_pushSupported) return '';
          final state = _state(owner);
          if (state.syncing) return '同步中';
          if (state.status.startsWith('同步失败')) return state.status;
          return state.enabled ? '推送已启用' : '推送 · ${state.status}';
        },
      ),
    );
    if (!mounted || action == null || ModalRoute.of(context)?.isCurrent != true)
      return null;
    if (action == MachineAction.all) {
      _chooseMachine(c, all: true);
      return null;
    }
    if (action is MachineProfile) {
      final owner = machines.find(action.id);
      try {
        if (owner != null &&
            (_state(owner).syncing ||
                _taskOpen.containsKey(owner) ||
                owner.sending)) {
          throw StateError('请等待当前电脑的操作结束');
        }
        var revokeFailed = owner == null;
        if (owner != null && _state(owner).enabled) {
          await _syncPush(enable: false, owner: owner);
          revokeFailed = _state(owner).enabled;
        }
        if (!mounted) return null;
        await machines.forget(action);
        if (!mounted) return null;
        _push.remove(owner);
        _newAttempts.remove(owner);
        _queue.removeWhere((k, _) => k.$1 == owner);
        _history.removeWhere((k, _) => k.$2 == owner);
        if (_pendingOwner == owner) {
          _opening++;
          _pending = _pendingOwner = null;
        }
        if (c == owner) {
          final next = machines.connected.firstOrNull;
          if (next == null) {
            Navigator.pop(context);
            return null;
          }
          _chooseMachine(next, all: _all);
        }
        if (revokeFailed && mounted)
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('本机已移除连接，请在原电脑撤销设备授权及推送。')),
          );
      } catch (error) {
        if (mounted) setState(() => _localError = error.toString());
      }
      return null;
    }
    final target = action is RoveController
        ? action
        : action == MachineAction.add
        ? await widget.addMachine?.call(context)
        : null;
    if (!mounted || target == null || target.disposed) return null;
    if (!targetOnly) _chooseMachine(target);
    return target;
  }

  Future<void> _terminal() async {
    final owner = _all && _multiple ? await _pickMachine(targetOnly: true) : c;
    if (owner == null || !mounted || owner.disposed) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => TerminalPage(controller: owner)),
    );
  }

  Future<void> _refresh({bool single = false}) async {
    try {
      await _across(single ? [c] : _scope, (owner) => owner.refresh());
    } catch (error) {
      if (mounted) setState(() => _localError = error.toString());
    }
  }

  Future<void> _loadDisplay() async {
    try {
      final value = await bridge.toolSheets();
      if (mounted)
        setState(() {
          for (final owner in _owners) {
            owner.toolSheets = value;
          }
        });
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
    for (final owner in _owners) {
      _bind(owner);
    }
    fleet?.onJoined = (owner) {
      if (!mounted) return;
      _bind(owner);
      if (!kIsWeb) unawaited(_syncPush(owner: owner));
      if (_active.isHistory && _all)
        unawaited(_historyPage(_active, owner: owner));
    };
    if (kIsWeb) {
      _canLocal = browser.supported;
      _localEnabled = _permission = browser.enabled;
    }
    if (!kIsWeb) {
      _loadDisplay();
      bridge.listen((event) async {
        if (event == 'launchAvailable') await _consumeLaunch();
        if (event == 'pushTokenChanged') _syncAllPush();
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (widget.launch != null) {
          unawaited(_showNotice(widget.launch!));
        } else {
          _consumeLaunch();
        }
        _syncAllPush();
        fleet?.connectOthers();
      });
    }
    if (c.selected != null)
      WidgetsBinding.instance.addPostFrameCallback((_) => _open(c.selected!));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (fleet != null) {
        fleet!.resume();
      } else {
        c.resume();
      }
      if (!kIsWeb) {
        _consumeLaunch();
        _syncAllPush();
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      if (fleet != null) {
        fleet!.pause();
      } else {
        c.pause();
      }
    }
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

  void _bind(RoveController owner) {
    owner.onNotice = (notice) => _notice(owner, notice);
    owner.toolSheets = c.toolSheets;
  }

  void _syncAllPush() {
    unawaited(_across(_owners, (owner) => _syncPush(owner: owner)));
  }

  Future<String>? _registering;
  Future<void> _syncPush({
    bool? enable,
    bool? preview,
    RoveController? owner,
  }) async {
    final c = owner ?? this.c;
    if (!mounted || c.disposed) return;
    final state = _state(c);
    if (state.syncing) {
      state.refreshPending = true;
      return;
    }
    setState(() => state.syncing = true);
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
      if (!mounted || c.disposed || !_pushSupported) return;
      final info = await c.transport.request('/v1/push/device');
      if (!mounted || c.disposed) return;
      state.previewSupported = info.containsKey('preview');
      state.preview = info['preview'] == true;
      state.enabled =
          info['configured'] == true &&
          info['paired'] == true &&
          info['enabled'] == true;
      if (info['paired'] != true) {
        state.status = '需要使用设备配对登录';
        return;
      }
      if (enable == false) {
        await c.transport.request('/v1/push/device', body: {'enabled': false});
        state.enabled = false;
        state.status = '已关闭';
        return;
      }
      if (info['configured'] != true) {
        state.status = '电脑未配置华为推送服务';
        return;
      }
      if (!state.enabled && enable != true) {
        state.status = '未启用';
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
        if (state.enabled)
          await c.transport.request(
            '/v1/push/device',
            body: {'enabled': false},
          );
        state.enabled = false;
        state.status = '系统通知权限未允许';
        return;
      }
      final token = await (_registering ??= bridge.registerPush().whenComplete(
        () => _registering = null,
      ));
      if (!mounted || c.disposed) return;
      await c.transport.request(
        '/v1/push/device',
        body: {
          'enabled': true,
          'token': token,
          if (preview != null) 'preview': preview,
        },
      );
      if (preview != null) state.preview = preview;
      state.enabled = true;
      state.status = [
        '已注册',
        if (info['test'] == true) '测试通道',
        if (info['requested_category'] == 'WORK') '请求类别：工作事项',
        if (info['requested_category'] == 'MARKETING') '请求营销类提醒',
      ].join(' · ');
    } catch (e) {
      state.status = '同步失败：$e';
    } finally {
      if (mounted && !c.disposed) {
        setState(() => state.syncing = false);
        if (state.refreshPending) {
          state.refreshPending = false;
          unawaited(_syncPush(owner: c));
        }
      }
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

  Future<void> _showNotice(Object source, {RoveController? owner}) async {
    if (source is PushRoute &&
        source == _lastRoute &&
        _lastTap != null &&
        DateTime.now().difference(_lastTap!) < const Duration(seconds: 2))
      return;
    _lastTap = DateTime.now();
    final attempt = ++_opening;
    _pending = source;
    _pendingOwner = owner;
    try {
      final machine = switch (source) {
        PushRoute link => link.machine,
        RequestLink link => link.machineId,
        _ => null,
      };
      RoveController target = owner ?? this.c;
      if (machine != null && machine != target.identity['machine_id']) {
        final existing = fleet?.find(machine);
        final saved = fleet?.book.byId(machine);
        if (existing == null && saved == null)
          throw StateError('通知所属电脑不在本机，请先配对');
        target = existing ?? await fleet!.ensure(saved!);
      }
      if (!mounted || attempt != _opening) return;
      if (target.disposed ||
          (machine != null && target.identity['machine_id'] != machine)) {
        throw StateError('通知与电脑身份不匹配');
      }
      _pendingOwner = target;
      if (this.c != target || (machine != null && _all)) {
        _chooseMachine(target, all: machine == null && _all);
      }
      final c = target;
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
        if ((detail['kind'] == 'completed' &&
                field(detail, 'answer').isNotEmpty) ||
            detail['kind'] == 'failed') {
          setState(() {
            _pending = null;
            _localError = null;
          });
          if (source is PushRoute) _lastRoute = source;
          final open = await Navigator.push<bool>(
            context,
            MaterialPageRoute(
              builder: (_) => AnswerPage(
                controller: c,
                detail: detail,
                machineName: _multiple ? _name(c) : null,
              ),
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
          if (source is PushRoute) _lastRoute = source;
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
              machineName: _multiple ? _name(c) : null,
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
          if (source is PushRoute) _lastRoute = source;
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
      if (source is PushRoute) _lastRoute = source;
      await _open(
        id,
        owner: c,
        alreadySelected: c.selected == id && c.launch != null,
      );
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
    if (fleet != null) {
      fleet!.dispose();
    } else {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _open(
    String id, {
    bool archived = false,
    bool alreadySelected = false,
    RoveController? owner,
  }) async {
    final c = owner ?? this.c;
    if (c.disposed) return;
    if (this.c != c) _chooseMachine(c, all: _all);
    final existing = _taskOpen[c];
    if (existing != null) {
      if (!alreadySelected) await c.select(id, archived: archived);
      if (mounted && existing.isActive && !existing.isCurrent) {
        Navigator.of(
          context,
        ).popUntil((route) => route == existing || route.isFirst);
      }
      return;
    }
    final route = MaterialPageRoute<void>(
      builder: (_) =>
          TaskPage(controller: c, machineName: _multiple ? _name(c) : null),
    );
    _taskOpen[c] = route;
    try {
      if (!alreadySelected) await c.select(id, archived: archived);
      if (mounted && !c.disposed) await Navigator.of(context).push(route);
      if (!c.disposed) await c.select(null);
    } catch (e) {
      if (mounted) setState(() => _localError = e.toString());
    } finally {
      _taskOpen.remove(c);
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

  Future<void> _historyPage(
    _HomePage source, {
    bool next = false,
    RoveController? owner,
  }) async {
    assert(source.isHistory);
    if (owner == null) {
      final query = _query;
      await _across(
        _scope.where(
          (target) => !next || _history[(source, target)]?.next != null,
        ),
        (target) async {
          if (_query == query && _active == source)
            await _historyPage(source, next: next, owner: target);
        },
      );
      return;
    }
    final c = owner;
    final key = (source, c);
    final state = _history.putIfAbsent(key, _HistoryPage.new);
    final version = ++state.version;
    bool current() =>
        mounted && _history[key] == state && version == state.version;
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
      if (current() && source == _active && _scope.contains(c))
        _localError = '${_source(c)}$e';
    } finally {
      if (current()) setState(() => state.loading = false);
    }
  }

  Future<void> _create() async {
    final c = _all && _multiple ? await _pickMachine(targetOnly: true) : this.c;
    if (c == null || !mounted || !c.control || c.disposed || !c.connected)
      return;
    final fields = await showModalBottomSheet<Json>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 540),
      builder: (_) => NewSessionSheet(
        controller: c,
        machineName: _multiple ? _name(c) : null,
      ),
    );
    if (fields == null || !mounted || !c.control) return;
    final terminal = fields.containsKey('profile');
    try {
      if (_newAttempts[c] == null ||
          jsonEncode(_newAttempts[c]!['settings']) != jsonEncode(fields))
        _newAttempts[c] = {'command_id': commandId(), 'settings': fields};
      final receipt = await c.transport.request(
        terminal ? '/v1/terminals' : '/v1/tasks',
        body: {'command_id': _newAttempts[c]!['command_id'], ...fields},
      );
      _newAttempts.remove(c);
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
      await _open(field(receipt, 'task_id'), owner: c);
    } catch (e) {
      if (mounted) setState(() => _localError = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: fleet ?? c,
    builder: (context, _) {
      final theme = Theme.of(context), scheme = theme.colorScheme;
      final wide = MediaQuery.sizeOf(context).width >= 840;

      final pending = _scope.fold<int>(
        0,
        (count, c) =>
            count +
            c.tasks.fold<int>(
              0,
              (n, t) => n + (t['pending_count'] as num? ?? 0).toInt(),
            ) +
            c.notifications
                .where(
                  (n) =>
                      n['kind'] == 'native_permission' && n['status'] == 'open',
                )
                .length,
      );
      void go(int tab) => _go(tab, pending);
      final badge = pending > 0 ? pending : _unread;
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
        floatingActionButton:
            _tab == 0 && _scope.any((owner) => owner.control) && !_searching
            ? FloatingActionButton.extended(
                onPressed:
                    _scope.any((owner) => owner.control && owner.connected)
                    ? _create
                    : null,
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
          onPressed: _terminal,
        ),
      ],
      if (index == 1 &&
          inbox &&
          !(_all && _multiple) &&
          c.control &&
          c.notifications.isNotEmpty)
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
            await _refresh(single: index == 2);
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
                                (page, _) => page.$1 != _active,
                              );
                            }),
                            onSubmitted: (_) {
                              if (_active.isHistory) _historyPage(_active);
                            },
                          )
                        : fleet == null
                        ? Text(
                            ['会话', '待处理', '我的电脑'][index],
                            style: theme.textTheme.headlineLarge,
                          )
                        : Align(
                            alignment: Alignment.centerLeft,
                            child: Tooltip(
                              message: '切换电脑',
                              child: InkWell(
                                borderRadius: BorderRadius.circular(12),
                                onTap: () => _pickMachine(),
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    minHeight: 48,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        _all && index != 2 && _multiple
                                            ? Icons.devices_rounded
                                            : Icons.computer_rounded,
                                        size: 21,
                                        color: theme.colorScheme.primary,
                                      ),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        child: Text(
                                          _all && index != 2 && _multiple
                                              ? '全部电脑'
                                              : _name(c),
                                          style: theme.textTheme.titleLarge,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      const Icon(Icons.expand_more_rounded),
                                    ],
                                  ),
                                ),
                              ),
                            ),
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
                      _HomePage.notices: _unread == 0 ? '通知' : '通知 · $_unread',
                    },
                    selected: _active,
                    onChanged: _showPage,
                  ),
                ),
            ],
          ),
        ),
        if (_all &&
            _multiple &&
            index != 2 &&
            (fleet!.errors.isNotEmpty ||
                _owners.any((owner) => !owner.connected)))
          TextButton.icon(
            icon: const Icon(Icons.cloud_off_outlined, size: 16),
            label: Text(
              '${_owners.where((o) => o.connected).length} 台在线 · 查看连接',
            ),
            onPressed: () => _pickMachine(),
          ),
        if (((!_all || !_multiple || index == 2) &&
                (!c.connected || c.error != null)) ||
            _localError != null)
          MaterialBanner(
            content: Text(_localError ?? c.error ?? '正在连接电脑…'),
            actions: [
              if (_pending != null)
                TextButton(
                  onPressed: () => _showNotice(_pending!, owner: _pendingOwner),
                  child: const Text('重试通知'),
                ),
              TextButton(
                onPressed: () {
                  setState(() => _localError = null);
                  unawaited(_refresh(single: index == 2));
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
        await _refresh();
        if (mounted && page.isHistory && _active == page)
          await _historyPage(page);
      },
      child: _sessions(page),
    );
  }

  Widget _sessions(_HomePage source) {
    final pages = _scope.map((owner) => _history[(source, owner)]);
    final loading =
        source.isHistory && pages.any((p) => p == null || p.loading);
    final live = source == _HomePage.live;
    final list = sessionTree(
      _collect(
        (c) =>
            (live
                    ? c.tasks.where(isCurrentSession)
                    : _history[(source, c)]?.items ?? const <Json>[])
                .where(
                  (task) =>
                      (_query.isEmpty ||
                          '${task['title']} ${task['id']} ${task['workspace']} ${task['subagent'] ?? ''}'
                              .toLowerCase()
                              .contains(_query.toLowerCase())) &&
                      (!live ||
                          _filter == 'all' ||
                          _filter == 'attention' &&
                              (task['pending_count'] as num? ?? 0) > 0 ||
                          _filter == 'running' &&
                              [
                                'running',
                                'starting',
                              ].contains(task['status']) ||
                          _filter == 'idle' &&
                              [
                                'idle',
                                'failed',
                                'interrupted',
                              ].contains(task['status'])),
                ),
        'updated_at_ms',
      ),
    );
    return CustomScrollView(
      key: PageStorageKey('sessions-${source.name}$_scopeKey'),
      primary: false,
      physics: const AlwaysScrollableScrollPhysics(),
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
          sliver: SliverToBoxAdapter(
            child: Column(
              children: [
                if (live &&
                    _scope.any(
                      (owner) => owner.tasks.any(
                        (task) => (task['pending_count'] as num? ?? 0) > 0,
                      ),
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
            final owner = list[index].owner,
                task = list[index].data,
                status = field(task, 'status');
            final pending = (task['pending_count'] as num? ?? 0).toInt();
            final running = ['running', 'starting'].contains(status);
            final workspace = (task['workspace'] as Map?)?['name'] ?? 'Codex';
            final depth = list[index].depth;
            final agent = (task['subagent'] as Map?)?['name'];
            final theme = Theme.of(context), scheme = theme.colorScheme;
            return Padding(
              key: ValueKey((owner, task['id'])),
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
                      contentPadding: EdgeInsets.fromLTRB(
                        16 + depth.clamp(0, 4) * 16.0,
                        10,
                        16,
                        10,
                      ),
                      leading: RoveIconTile(
                        pending > 0
                            ? Icons.pending_actions_rounded
                            : depth > 0
                            ? Icons.subdirectory_arrow_right_rounded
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
                        [
                          if (depth > 0) agent ?? '子 Agent',
                          sessionTitle(task),
                        ].join(' · '),
                        style: theme.textTheme.titleMedium,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          '${_source(owner)}${pending > 0 ? "$pending 项待处理" : statusLabel(status)} · $workspace · ${_updated(task["updated_at_ms"])}',
                          style: theme.textTheme.bodySmall,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      onTap: () => _open(
                        field(task, 'id'),
                        owner: owner,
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
        if (!live && pages.any((p) => p?.next != null))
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
    final rows = _collect(
      (c) => [
        ...c.tasks.where((task) => (task['pending_count'] as num? ?? 0) > 0),
        for (final n in c.notifications)
          if (n['kind'] == 'native_permission' && n['status'] == 'open')
            {
              'title': '原生工具审批',
              'pending_count': 1,
              'notice': n['id'],
              'updated_at_ms': n['created_at_ms'],
            },
      ],
      'updated_at_ms',
    );
    return rows.isEmpty
        ? const RoveEmptyState(
            icon: Icons.task_alt_rounded,
            title: '当前没有待处理事项',
            message: '需要审批或回答时，会显示在这里。',
          )
        : ListView.builder(
            key: PageStorageKey('attention$_scopeKey'),
            primary: false,
            padding: const EdgeInsets.all(20),
            itemCount: rows.length,
            itemBuilder: (context, index) {
              final owner = rows[index].owner, data = rows[index].data;
              return Card(
                child: ListTile(
                  leading: const Icon(Icons.pending_actions),
                  title: Text(field(data, 'title')),
                  subtitle: Text(
                    '${_source(owner)}${data['pending_count']} 项请求',
                  ),
                  onTap: () => data['notice'] != null
                      ? _showNotice(data['notice'], owner: owner)
                      : _open(field(data, 'id'), owner: owner),
                ),
              );
            },
          );
  }

  Widget _notices() {
    final rows = _collect((owner) => owner.notifications, 'created_at_ms');
    final clearing = _scope.any((owner) => owner.clearingNotices);
    final fetching = _scope.any((owner) => owner.fetchingNotices);
    return ListView.builder(
      key: PageStorageKey('notices$_scopeKey'),
      primary: false,
      padding: const EdgeInsets.all(20),
      itemCount: rows.length + 2,
      itemBuilder: (context, position) {
        if (position == 0)
          return Column(
            children: [
              if (clearing) const LinearProgressIndicator(),
              if (_cleanupResult != null)
                Text(
                  _cleanupResult!,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              if (_unread > 0)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    icon: const Icon(Icons.done_all_rounded),
                    label: const Text('全部已读'),
                    onPressed: _readingAll || clearing ? null : () => _mark(),
                  ),
                ),
            ],
          );
        final index = position - 1;
        if (index == rows.length)
          return Column(
            children: [
              if (rows.isEmpty)
                const RoveEmptyState(
                  icon: Icons.notifications_none_rounded,
                  title: '暂无通知',
                  message: '会话进展与处理记录会出现在这里。',
                ),
              TextButton(
                onPressed: fetching ? null : () => _reloadNotices(),
                child: const Text('刷新通知'),
              ),
              if (_scope.any((owner) => owner.noticeCursor != null))
                TextButton(
                  onPressed: fetching ? null : () => _reloadNotices(more: true),
                  child: const Text('加载更早通知'),
                ),
            ],
          );
        final c = rows[index].owner, notice = rows[index].data;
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
          if (_multiple) _name(c),
          if (project != null) project,
          if (cli != null) cli,
        ].join(' · ');
        final title = notice['result_title'] ?? task?['title'];
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Card(
            child: ListTile(
              onLongPress: c.control && RoveController.removableNotice(notice)
                  ? () => _clearHistory(notice, c)
                  : null,
              trailing: notice['read_at_ms'] != null
                  ? c.control && RoveController.removableNotice(notice)
                        ? IconButton(
                            tooltip: '删除通知',
                            icon: const Icon(Icons.delete_outline_rounded),
                            onPressed: c.clearingNotices || c.fetchingNotices
                                ? null
                                : () => _clearHistory(notice, c),
                          )
                        : null
                  : IconButton(
                      tooltip: '标为已读',
                      icon: const Icon(Icons.done_rounded),
                      onPressed: _readingAll ? null : () => _mark(notice, c),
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
              onTap: () => _showNotice(field(notice, 'id'), owner: c),
            ),
          ),
        );
      },
    );
  }

  Widget _machine() {
    final c = this.c;
    return ListView(
      key: PageStorageKey('machine:${c.identity['machine_id']}'),
      primary: false,
      padding: const EdgeInsets.all(20),
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const RoveIconTile(Icons.computer_rounded),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _name(c),
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const SizedBox(height: 3),
                          Tooltip(
                            message: c.transport.base.origin,
                            child: Text(
                              c.transport.base.origin,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                const Divider(),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    RoveStatus(
                      c.connected ? '连接正常' : '连接中断',
                      active: c.connected,
                    ),
                    Text(
                      [
                        if (field(c.workbench, 'version').isNotEmpty)
                          'Codex ${c.workbench['version']}',
                        c.control ? '此设备可操作' : '此设备仅查看',
                      ].join(' · '),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (fleet != null)
          ListTile(
            leading: const Icon(Icons.devices_rounded),
            title: const Text('切换与管理电脑'),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: () => _pickMachine(),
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
                onTap: () async {
                  await Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => SettingsPage(controller: c),
                    ),
                  );
                  if (mounted) {
                    for (final owner in _owners) {
                      owner.toolSheets = c.toolSheets;
                    }
                  }
                },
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
                      : (value) => _syncPush(enable: value, owner: c),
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
                                if (_banner != null)
                                  _banner! ? '横幅已开启' : '横幅已关闭',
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
                      : (value) => _syncPush(preview: value, owner: c),
                ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        Card(
          child: ListTile(
            leading: const Icon(Icons.logout),
            title: Text(_multiple ? '断开所有电脑' : '断开此客户端'),
            subtitle: const Text('电脑上的 Agent 继续运行'),
            onTap: () => Navigator.pop(context),
          ),
        ),
      ],
    );
  }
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
                      applicationVersion: '1.0.2',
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
