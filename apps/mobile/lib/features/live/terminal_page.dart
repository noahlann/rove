import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'voice.dart';
import 'directory_picker.dart';
import 'slash_commands.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:xterm/xterm.dart';
import '../../core/controller.dart';
import '../../core/transport.dart';

class TerminalPage extends StatefulWidget {
  const TerminalPage({
    super.key,
    required this.controller,
    this.initialPane,
    this.initialCommand,
  });
  final String? initialPane;
  final String? initialCommand;
  final RoveController controller;
  @override
  State<TerminalPage> createState() => _TerminalPageState();
}

class _TerminalPageState extends State<TerminalPage>
    with WidgetsBindingObserver {
  late Terminal _terminal;
  final _client = commandId(),
      _focus = FocusNode(),
      _textInput = TextEditingController();
  RoveController get c => widget.controller;
  List<Json> _items = [], _profiles = [];
  List<Json> _recent = [];
  static final _uuid = RegExp(
    r'^[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$',
  );
  String? _id, _error, _token;
  String _epoch = '';
  final _scroll = ScrollController();
  String? _visiblePane() =>
      mounted &&
          _epoch.isNotEmpty &&
          _error == null &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
          ModalRoute.of(context)?.isCurrent == true &&
          _scroll.positions.length == 1 &&
          _scroll.position.hasContentDimensions &&
          _scroll.position.extentAfter < 48
      ? _id
      : null;
  Json _lease = {};
  BigInt _cursor = BigInt.zero;
  WebSocketChannel? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _renew, _drainTimer;
  int _opening = 0, _queuedBytes = 0, _refresh = 0;
  bool _sending = false, _showTextInput = false;
  final _queue = <String>[];
  StreamController<List<int>>? _decoded;
  bool get owns =>
      _token != null && _lease['owner'] == _client && _epoch.isNotEmpty;

  Future<void> _voiceDraft() async {
    final fence = (_id, _epoch, _token);
    bool valid() => mounted && owns && (_id, _epoch, _token) == fence;
    final original = _textInput.value;
    final result = await voiceInput(context, c, valid: valid);
    if (!valid() || result == null || original.text != _textInput.text) return;
    if (result.keyboard) {
      _draftFocus.requestFocus();
      return;
    }
    try {
      final spoken = result.text.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
      _textInput.value = insertSpeech(original, spoken, 4000);
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  final _draftFocus = FocusNode();
  @override
  void initState() {
    super.initState();
    c.viewingTerminal = _visiblePane;
    WidgetsBinding.instance.addObserver(this);
    if (widget.initialPane == null) {
      _load();
    } else {
      if (widget.initialCommand != null) {
        _textInput.text = widget.initialCommand!;
        _showTextInput = true;
      }
      _open(widget.initialPane!);
    }
    _renew = Timer.periodic(const Duration(seconds: 10), (_) {
      if (owns)
        _operation('renew').catchError((Object error) {
          if (mounted)
            setState(() {
              _token = null;
              _error = error.toString();
            });
          return <String, dynamic>{};
        });
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _release();
      _socket?.sink.close();
    } else if (state == AppLifecycleState.resumed && _id != null) {
      _open(_id!);
    }
  }

  Future<void> _load() async {
    final refresh = ++_refresh;
    bool current() => mounted && refresh == _refresh && _id == null;
    try {
      final data = await c.transport.request('/v1/terminals');
      if (!current()) return;
      setState(() {
        _items = objects(data['items']);
        _profiles = objects(
          data['profiles'],
        ).where((profile) => profile['installed'] == true).toList();
        _recent = [];
        _error = null;
      });
      if (!c.control || !_profiles.any((p) => p['resume'] == true)) return;
      final observations = await c.transport.request('/v1/observations');
      if (current() && c.control)
        setState(() {
          _recent = objects(observations['items'])
              .where(
                (row) =>
                    const {'claude', 'grok'}.contains(row['provider']) &&
                    _uuid.hasMatch(field(row, 'native_session_id')) &&
                    _profiles.any(
                      (p) => p['id'] == row['provider'] && p['resume'] == true,
                    ),
              )
              .take(8)
              .toList();
        });
    } catch (e) {
      if (current()) setState(() => _error = e.toString());
    }
  }

  bool _applyLease(Json next) {
    if (next['epoch'] != _epoch ||
        (next['generation'] as num? ?? 0) < (_lease['generation'] as num? ?? 0))
      return false;
    if (next['generation'] == _lease['generation']) {
      for (final field in ['input_sequence', 'size_version']) {
        if ((next[field] as num? ?? 0) < (_lease[field] as num? ?? 0))
          next[field] = _lease[field];
      }
    }
    _lease = next;
    if (_lease['owner'] != _client) {
      _token = null;
      _queue.clear();
      _queuedBytes = 0;
    }
    return true;
  }

  Future<void> _open(String id) async {
    final opening = ++_opening;
    try {
      await _release();
      await _subscription?.cancel();
      await _socket?.sink.close();
      if (opening != _opening || !mounted) return;
      _decoded?.close();
      _terminal = Terminal(maxLines: 1500)..onOutput = _input;
      _decoded = StreamController<List<int>>(sync: true);
      utf8.decoder
          .bind(_decoded!.stream)
          .listen(
            _terminal.write,
            onError: (Object e) {
              if (mounted && opening == _opening)
                setState(() => _error = e.toString());
            },
          );
      setState(() {
        _id = id;
        _token = null;
        _epoch = '';
        _lease = {};
        _cursor = BigInt.zero;
        _queue.clear();
        _queuedBytes = 0;
        _error = '正在接回原生终端…';
      });
      final socket = c.transport.socket(
        '/v1/terminals/${Uri.encodeComponent(id)}/events',
      );
      _socket = socket;
      await socket.ready;
      if (opening != _opening || !mounted) {
        await socket.sink.close();
        return;
      }
      socket.sink.add(
        jsonEncode({'type': 'authenticate', 'token': c.transport.token}),
      );
      _subscription = socket.stream.listen(
        (dynamic raw) {
          if (opening != _opening || !mounted) return;
          try {
            if (raw is! String || raw.length > 1048576)
              throw StateError('终端帧过大');
            final frame = jsonDecode(raw) as Json;
            switch (frame['type']) {
              case 'terminal_snapshot':
                _epoch = field(frame, 'epoch');
                _cursor = BigInt.parse(field(frame, 'cursor'));
                _lease = Json.from(frame['lease'] as Map);
                _terminal.resize(
                  (frame['cols'] as num).toInt(),
                  (frame['rows'] as num).toInt(),
                );
                _decoded!.add(base64Decode(field(frame, 'data')));
                _error = null;
                break;
              case 'terminal_output':
                if (frame['epoch'] != _epoch ||
                    BigInt.parse(field(frame, 'cursor')) !=
                        _cursor + BigInt.one)
                  throw StateError('终端输出出现缺口，请重新连接');
                _cursor += BigInt.one;
                _decoded!.add(base64Decode(field(frame, 'data')));
                break;
              case 'terminal_lease':
                _applyLease(Json.from(frame['lease'] as Map));
                break;
              default:
                throw StateError(field(frame, 'message', '终端连接需要刷新'));
            }
            if (frame['type'] != 'terminal_output') setState(() {});
          } catch (e) {
            setState(() => _error = e.toString());
            socket.sink.close();
          }
        },
        onDone: () {
          if (mounted && opening == _opening)
            setState(() {
              _token = null;
              _epoch = '';
              _error = '观看已断开，电脑上的原生进程继续运行。';
            });
        },
        onError: (Object e) {
          if (mounted && opening == _opening)
            setState(() => _error = e.toString());
        },
      );
    } catch (error) {
      if (mounted && opening == _opening)
        setState(() {
          _token = null;
          _epoch = '';
          _error = error.toString();
        });
    }
  }

  Future<Json> _operation(String kind, {Json data = const {}}) async {
    final id = _id, epoch = _epoch;
    final result = await c.transport.request(
      '/v1/terminals/${Uri.encodeComponent(id!)}/actions/$kind',
      body: {
        'client_id': _client,
        'lease_token': _token,
        'generation': _lease['generation'],
        ...data,
      },
    );
    if (_id == id && _epoch == epoch && result['lease'] is Map)
      _applyLease(Json.from(result['lease'] as Map));
    return result;
  }

  Future<void> _acquire([bool take = false]) async {
    if (take) {
      final yes = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('接管终端输入'),
          content: Text('当前输入方：${_lease['owner'] ?? '无人'}。接管后其他设备的输入授权立即失效。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('接管'),
            ),
          ],
        ),
      );
      if (yes != true || !mounted) return;
    }
    try {
      final id = _id;
      final result = await c.transport.request(
        '/v1/terminals/${Uri.encodeComponent(id!)}/lease',
        body: {'client_id': _client, 'take_over': take},
      );
      if (mounted &&
          id == _id &&
          _applyLease(Json.from(result['lease'] as Map))) {
        setState(() => _token = result['token'] as String?);
        _focus.requestFocus();
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _release() async {
    if (_token == null) return;
    final operation = _operation('release');
    _token = null;
    _queue.clear();
    _queuedBytes = 0;
    await operation.catchError((_) => <String, dynamic>{});
  }

  void _input(String text) {
    _enqueue(text);
  }

  bool _enqueue(String text) {
    if (!owns || text.isEmpty) return false;
    final size = utf8.encode(text).length;
    if (size > 4096 || _queuedBytes + size > 8192 || _queue.length >= 64) {
      setState(() => _error = '输入队列已满，此次输入未发送');
      return false;
    }
    _queue.add(text);
    _queuedBytes += size;
    _drainTimer ??= Timer(const Duration(milliseconds: 20), _drain);
    return true;
  }

  Future<void> _drain() async {
    _drainTimer = null;
    if (_sending) return;
    _sending = true;
    try {
      while (_queue.isNotEmpty && owns) {
        var text = _queue.removeAt(0);
        _queuedBytes -= utf8.encode(text).length;
        while (_queue.isNotEmpty &&
            utf8.encode(text + _queue.first).length <= 4096) {
          final next = _queue.removeAt(0);
          text += next;
          _queuedBytes -= utf8.encode(next).length;
        }
        final sequence = (_lease['input_sequence'] as num? ?? 0).toInt() + 1,
            generation = _lease['generation'],
            epoch = _epoch;
        await _operation(
          'input',
          data: {
            'sequence': sequence,
            'command_id': 't-$epoch-$generation-$sequence',
            'data': base64Encode(utf8.encode(text)),
          },
        );
        if (_epoch == epoch && _lease['generation'] == generation)
          _lease['input_sequence'] = sequence;
      }
    } catch (e) {
      _queue.clear();
      _queuedBytes = 0;
      _token = null;
      if (mounted) setState(() => _error = '$e；输入未自动重发，请核对原生画面。');
    } finally {
      _sending = false;
    }
  }

  Future<void> _create(String provider, [Json? existing]) async {
    if (!c.control || _profiles.isEmpty) return;
    final profile = provider;
    final selected = _profiles.firstWhere((p) => p['id'] == profile);
    String action = existing == null
        ? 'new'
        : (selected['background_attach'] == true &&
                  existing['kind'] != 'session_end'
              ? 'attach'
              : 'resume');
    String session = existing == null
        ? ''
        : field(existing, 'native_session_id');
    var workspace = initialDirectory(c);
    Json? attempt;
    String? failure;
    bool busy = false;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialog) => AlertDialog(
          scrollable: true,
          title: Text(
            const {
                  'claude': 'Claude Code',
                  'grok': 'Grok',
                  'shell': 'Shell',
                  'codex': 'Codex',
                }[profile] ??
                profile,
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.folder_outlined),
                title: Text(field(workspace, 'name')),
                subtitle: Text(
                  field(workspace, 'path'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: busy
                    ? null
                    : () async {
                        final next = await pickDirectory(context, c, workspace);
                        if (context.mounted && next != null)
                          setDialog(() => workspace = next);
                      },
              ),
              if (selected['resume'] == true) ...[
                DropdownButton<String>(
                  value: action,
                  isExpanded: true,
                  items: [
                    if (existing == null)
                      const DropdownMenuItem(value: 'new', child: Text('新建会话')),
                    if (selected['background_attach'] == true)
                      const DropdownMenuItem(
                        value: 'attach',
                        child: Text('接入后台会话'),
                      ),
                    const DropdownMenuItem(
                      value: 'resume',
                      child: Text('恢复历史 · 新进程'),
                    ),
                  ],
                  onChanged: busy ? null : (v) => setDialog(() => action = v!),
                ),
                if (existing != null)
                  SelectableText(
                    session,
                    style: Theme.of(context).textTheme.bodySmall,
                  )
                else if (action != 'new')
                  TextField(
                    key: ValueKey(profile),
                    enabled: !busy,
                    autocorrect: false,
                    decoration: const InputDecoration(
                      labelText: '原生会话 ID',
                      hintText: 'UUID',
                    ),
                    onChanged: (v) => session = v.trim(),
                  ),
              ],
              if (failure != null)
                Text(
                  failure!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: busy ? null : () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: busy || workspace['id'] == null
                  ? null
                  : () async {
                      if (action != 'new' && !_uuid.hasMatch(session)) {
                        setDialog(() => failure = '请输入有效的原生会话 UUID');
                        return;
                      }
                      setDialog(() {
                        busy = true;
                        failure = null;
                      });
                      try {
                        final settings = {
                          'workspace_id': workspace['id'],
                          'profile': profile,
                          'name': 'Rove $profile',
                          if (action != 'new') ...{
                            'native_action': action,
                            'session_id': session,
                          },
                        };
                        if (attempt == null ||
                            attempt!['profile'] != profile ||
                            attempt!['workspace_id'] != workspace['id'] ||
                            attempt!['session_id'] != settings['session_id'] ||
                            attempt!['native_action'] !=
                                settings['native_action'])
                          attempt = {'command_id': commandId(), ...settings};
                        final result = await c.transport.request(
                          '/v1/terminals',
                          body: attempt,
                        );
                        if (!context.mounted || !mounted) return;
                        Navigator.pop(context);
                        await _load();
                        if (!mounted) return;
                        await _open(field(result, 'id'));
                      } catch (e) {
                        if (context.mounted)
                          setDialog(() => failure = e.toString());
                      } finally {
                        if (context.mounted) setDialog(() => busy = false);
                      }
                    },
              child: Text(switch (action) {
                'attach' => '接入后台',
                'resume' => '恢复历史',
                _ => '启动',
              }),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _paste() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain),
        text = data?.text ?? '';
    if (!mounted || text.isEmpty) return;
    if (utf8.encode(text).length > 4000 ||
        RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]').hasMatch(text)) {
      setState(() => _error = '粘贴限4000字节，不接受控制字符');
      return;
    }
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('粘贴到终端'),
        content: SingleChildScrollView(child: SelectableText(text)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('粘贴，不自动回车'),
          ),
        ],
      ),
    );
    if (yes == true) _input('\x1b[200~$text\x1b[201~');
  }

  Future<void> _closeTerminal() async {
    final id = _id;
    if (id == null || !owns || !id.startsWith('own:')) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('结束此终端'),
        content: const Text('此操作会结束 Rove 创建的终端及其中运行的进程。仅离开页面会保留执行。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('结束终端'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted || id != _id) return;
    try {
      await _operation('close', data: {'command_id': commandId()});
      await _socket?.sink.close();
      if (mounted)
        setState(() {
          _id = null;
          _token = null;
          _error = '此终端已结束';
        });
      await _load();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  @override
  void dispose() {
    if (c.viewingTerminal == _visiblePane) c.viewingTerminal = null;
    _scroll.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _opening++;
    _renew?.cancel();
    _drainTimer?.cancel();
    _release();
    _subscription?.cancel();
    _socket?.sink.close();
    _decoded?.close();
    _focus.dispose();
    _draftFocus.dispose();
    _textInput.dispose();
    super.dispose();
  }

  Future<void> _menu(String value) async {
    switch (value) {
      case 'take':
        return _acquire(true);
      case 'release':
        await _release();
        if (mounted) setState(() {});
        return;
      case 'close':
        return _closeTerminal();
      case 'retry':
        return _open(_id!);
      case 'resize':
        try {
          await _operation(
            'resize',
            data: {
              'command_id': commandId(),
              'cols': _terminal.viewWidth.clamp(20, 240),
              'rows': _terminal.viewHeight.clamp(5, 100),
              'size_version': _lease['size_version'] ?? 0,
            },
          );
        } catch (e) {
          if (mounted) setState(() => _error = e.toString());
        }
    }
  }

  Future<void> _commands() async {
    final scope = (_id, _epoch, _token);
    final choice = await slashPalette(context, terminal: true);
    if (!mounted || !owns || choice == null || scope != (_id, _epoch, _token))
      return;
    final text = _textInput.value;
    try {
      _textInput.value = insertSpeech(text, choice, 4000);
      setState(() => _showTextInput = true);
    } catch (e) {
      setState(() => _error = e.toString());
    }
  }

  Future<void> _leavePane() async {
    ++_opening;
    await _release();
    await _subscription?.cancel();
    await _socket?.sink.close();
    if (!mounted) return;
    setState(() {
      _id = null;
      _error = null;
      _showTextInput = false;
      _textInput.clear();
    });
    await _load();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _id == null,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop && _id != null) _leavePane();
    },
    child: Scaffold(
      appBar: AppBar(
        leading: _id == null ? null : BackButton(onPressed: _leavePane),
        title: Text(
          _id == null
              ? '终端'
              : owns
              ? '正在控制'
              : '仅查看',
        ),
        actions: [
          if (_id == null)
            IconButton(
              tooltip: '刷新',
              onPressed: _load,
              icon: const Icon(Icons.refresh),
            ),
          if (_id != null) ...[
            if (c.control && !owns && _epoch.isNotEmpty)
              TextButton(
                onPressed: () => _acquire(),
                child: const Text('控制输入'),
              ),
            PopupMenuButton<String>(
              onSelected: _menu,
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'retry', child: Text('重新连接')),
                if (!owns && c.identity['admin'] == true)
                  const PopupMenuItem(value: 'take', child: Text('接管输入')),
                if (owns) ...[
                  const PopupMenuItem(value: 'release', child: Text('释放控制')),
                  const PopupMenuItem(value: 'resize', child: Text('同步尺寸')),
                  if (_id!.startsWith('own:'))
                    const PopupMenuItem(value: 'close', child: Text('结束终端')),
                ],
              ],
            ),
          ],
        ],
      ),
      body: Column(
        children: [
          if (_error != null)
            Padding(padding: const EdgeInsets.all(12), child: Text(_error!)),
          if (_id == null)
            Expanded(
              child: ListView(
                padding: const EdgeInsets.all(20),
                children: [
                  Text(
                    '电脑上的终端',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  if (_items.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 24),
                      child: Text('暂无可接入的 tmux 会话'),
                    ),
                  for (final item in _items)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Card(
                        child: ListTile(
                          leading: const Icon(Icons.terminal),
                          title: Text(
                            '${item['command']} · ${item['name']}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            item['exited'] == true
                                ? '已退出'
                                : field(item, 'workspace'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () => _open(field(item, 'id')),
                        ),
                      ),
                    ),
                  if (c.control) ...[
                    if (_recent.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      ExpansionTile(
                        title: const Text('最近的助手会话'),
                        children: [
                          for (final item in _recent)
                            ListTile(
                              title: Text(
                                '${item['provider'] == 'claude' ? 'Claude Code' : 'Grok'} · ${field(item, 'native_session_id').substring(0, 8)}',
                              ),
                              subtitle: Text(
                                const {
                                      'session_end': '已结束',
                                      'session_start': '已启动',
                                      'turn_stopped': '本轮停止',
                                      'notification': '有提醒',
                                      'failed': '执行失败',
                                    }[item['kind']] ??
                                    '最近活动',
                              ),
                              trailing: const Icon(Icons.chevron_right_rounded),
                              onTap: () =>
                                  _create(field(item, 'provider'), item),
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 20),
                    Text(
                      '启动或接回',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 12),
                    Card(
                      child: Column(
                        children: [
                          for (final profile in _profiles)
                            ListTile(
                              leading: Icon(
                                profile['id'] == 'shell'
                                    ? Icons.terminal
                                    : Icons.chat_bubble_outline_rounded,
                              ),
                              title: Text(
                                const {
                                      'claude': 'Claude Code',
                                      'grok': 'Grok',
                                      'codex': 'Codex',
                                      'shell': 'Shell',
                                      'gemini': 'Gemini',
                                    }[profile['id']] ??
                                    field(profile, 'id'),
                              ),
                              subtitle: profile['resume'] == true
                                  ? Text(
                                      profile['background_attach'] == true
                                          ? '新建、接入后台或恢复历史'
                                          : '新建或恢复历史',
                                    )
                                  : null,
                              trailing: const Icon(Icons.chevron_right),
                              onTap: () => _create(field(profile, 'id')),
                            ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            )
          else ...[
            Expanded(
              child: TerminalView(
                _terminal,
                scrollController: _scroll,
                key: ObjectKey(_terminal),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 12,
                ),
                textStyle: const TerminalStyle(
                  fontFamily: 'RoveMono',
                  height: 1.4,
                  fontFamilyFallback: ['RoveCjk', 'monospace'],
                ),
                focusNode: _focus,
                readOnly: !owns,
                autofocus: false,
                hardwareKeyboardOnly: false,
                onSecondaryTapDown: (details, offset) => _paste(),
              ),
            ),
            if (_showTextInput)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _textInput,
                        focusNode: _draftFocus,
                        enabled: owns,
                        minLines: 1,
                        maxLines: 3,
                        inputFormatters: [
                          TextInputFormatter.withFunction(
                            (old, next) => utf8.encode(next.text).length <= 4000
                                ? next
                                : old,
                          ),
                        ],
                        decoration: const InputDecoration(
                          labelText: '终端文本',
                          helperText: '发送原文，不追加回车；多行文本会执行。',
                        ),
                      ),
                    ),
                    if (!kIsWeb && owns)
                      IconButton(
                        tooltip: '语音输入',
                        onPressed: _voiceDraft,
                        icon: const Icon(Icons.mic_none_rounded),
                      ),
                    TextButton(
                      onPressed: owns
                          ? () {
                              if (_enqueue(_textInput.text)) _textInput.clear();
                            }
                          : null,
                      child: const Text('输入文字'),
                    ),
                  ],
                ),
              ),
            if (owns)
              SafeArea(
                top: false,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: 'Codex 斜杠命令',
                        onPressed: _commands,
                        icon: const Icon(Icons.terminal_rounded),
                      ),
                      for (final key in {
                        'Ctrl-C': '\x03',
                        'Esc': '\x1b',
                        'Tab': '\t',
                        '↑': '\x1b[A',
                        '↓': '\x1b[B',
                        '←': '\x1b[D',
                        '→': '\x1b[C',
                      }.entries)
                        TextButton(
                          onPressed: owns ? () => _input(key.value) : null,
                          child: Text(key.key),
                        ),
                      TextButton(
                        onPressed: owns ? _paste : null,
                        child: const Text('粘贴'),
                      ),
                      TextButton(
                        onPressed: () =>
                            setState(() => _showTextInput = !_showTextInput),
                        child: const Text('文字输入'),
                      ),
                      TextButton(
                        onPressed: owns ? () => _input('\r') : null,
                        child: const Text('Enter'),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ],
      ),
    ),
  );
}
