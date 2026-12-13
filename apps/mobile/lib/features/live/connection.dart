import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import '../../core/controller.dart';
import '../../core/pairing.dart';
import '../../core/projection.dart';
import '../../core/transport.dart';
import '../../native/platform_bridge.dart';
import '../../design/widgets.dart';
import 'home.dart';

class ConnectionPage extends StatefulWidget {
  const ConnectionPage({super.key, required this.onToggleTheme});
  final VoidCallback onToggleTheme;
  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

class _ConnectionPageState extends State<ConnectionPage> {
  final _endpoint = TextEditingController(
        text: const String.fromEnvironment('ROVE_ENDPOINT', defaultValue: ''),
      ),
      _token = TextEditingController(),
      _name = TextEditingController(text: '我的客户端');
  bool _manual = kIsWeb;
  bool _connecting = false,
      _inviting = false,
      _ticket = false,
      _remember = false;
  bool get _busy => _connecting || _inviting;
  String? _savedEndpoint;
  ({String endpoint, String token})? _paired;
  String? _error;
  static const _platform = RovePlatformBridge();

  void _listen() {
    _platform.listen((event) async {
      if (event == 'pairingAvailable' && mounted && !_busy) {
        await _invite(emulator: true);
      }
    });
  }

  Future<void> _invite({bool emulator = false}) async {
    if (_busy) return;
    setState(() {
      _inviting = true;
      _error = null;
    });
    PairingInvitation? confirmed;
    try {
      final text = emulator
          ? await _platform.consumePairing()
          : await _platform.scanPairing();
      if (text == null || !mounted) return;
      final invite = PairingInvitation.parse(text, emulator: emulator);
      if (invite.expired) throw const FormatException('邀请已过期，请在电脑上重新生成。');
      var remember = _remember;
      final accepted = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, update) => AlertDialog(
            scrollable: true,
            title: Text(emulator ? '配对模拟器' : '确认配对'),
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  invite.endpoint,
                  style: Theme.of(ctx).textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                Text(
                  invite.scope == 'control'
                      ? '可查看并操作会话，包括输入与审批。'
                      : '仅可查看会话，不可输入或审批。',
                ),
                if (invite.endpoint.startsWith('http:'))
                  const Text('回环地址，仅用于本机或模拟器。'),
                const SizedBox(height: 16),
                TextField(
                  controller: _name,
                  decoration: const InputDecoration(labelText: '设备名称'),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('安全保存连接'),
                  value: remember,
                  onChanged: (value) => update(() => remember = value == true),
                ),
                if (remember && _savedEndpoint != null)
                  const Text('连接成功后将替换已保存的连接。'),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确认配对'),
              ),
            ],
          ),
        ),
      );
      if (!mounted || accepted != true) return;
      if (invite.expired) throw const FormatException('邀请已过期，请在电脑上重新生成。');
      if (_name.text.trim().isEmpty) throw const FormatException('请填写设备名称后重试。');
      _remember = remember;
      confirmed = invite;
    } on FormatException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '扫码不可用，可改用手动票据：$e');
    } finally {
      if (mounted) setState(() => _inviting = false);
    }
    if (mounted && confirmed != null) {
      final address = confirmed.endpoint;
      setState(() {
        _paired = null;
        _ticket = true;
        _endpoint.text = address;
        _token.clear();
      });
      await _connect(invite: confirmed);
    }
  }

  @override
  void initState() {
    super.initState();
    if (kIsWeb && _endpoint.text.isEmpty) _endpoint.text = Uri.base.origin;
    if (!kIsWeb) {
      _listen();
      _restore();
    }
  }

  Future<void> _restore() async {
    try {
      final encoded = await const RovePlatformBridge().readDeviceCredential();
      if (encoded != null && mounted && !_busy && _token.text.isEmpty) {
        final value = jsonDecode(encoded) as Json;
        setState(() {
          _savedEndpoint = field(value, 'endpoint');
          _endpoint.text = _savedEndpoint!;
          _remember = true;
        });
        if (await const RovePlatformBridge().hasLaunchRequest() &&
            mounted &&
            !_busy &&
            !_ticket &&
            _token.text.isEmpty)
          await _connect();
      }
    } catch (error) {
      if (mounted) setState(() => _error = '读取系统安全存储失败：$error');
    }
    if (mounted && !_busy && _error == null) await _invite(emulator: true);
  }

  Future<void> _forget() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除本机保存的连接？'),
        content: Text('$_savedEndpoint\n电脑上的设备授权将保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      await const RovePlatformBridge().deleteDeviceCredential();
      if (mounted)
        setState(() {
          _savedEndpoint = null;
          _remember = false;
          _paired = null;
          _error = null;
          _token.clear();
        });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _connect({PairingInvitation? invite}) async {
    if (_busy) return;
    setState(() {
      _connecting = true;
      _error = null;
    });
    RoveController? controller;
    Projection? core;
    RoveTransport? transport;
    try {
      var token = invite?.ticket ?? _token.text;
      final endpoint = _endpoint.text;
      if (!_ticket && token.isEmpty && _paired?.endpoint == endpoint)
        token = _paired!.token;
      if (!_ticket && token.isEmpty && _remember) {
        final encoded = await const RovePlatformBridge().readDeviceCredential();
        if (encoded != null) {
          final saved = jsonDecode(encoded) as Json;
          if (saved['endpoint'] == endpoint) token = field(saved, 'token');
        }
      }
      transport = RoveTransport(endpoint, _ticket ? '' : token);
      if (kIsWeb && transport.base.origin != Uri.base.origin)
        throw StateError('请从目标电脑服务地址的 /client/ 打开 Web 客户端。');
      if (_ticket) {
        final result = await transport.request(
          '/v1/pairing/exchange',
          body: {
            'ticket': token,
            'name': _name.text,
            if (invite != null) 'expected_scope': invite.scope,
          },
        );
        token = field(result, 'token');
        transport.close();
        if (!mounted) {
          return;
        }
        setState(() {
          _paired = (endpoint: endpoint, token: token);
          _ticket = false;
          _token.clear();
        });
        transport = RoveTransport(endpoint, token);
      }
      if (token.length < 16) throw StateError('请输入连接密钥或有效配对票据');
      core = await Projection.open();
      controller = RoveController(transport, core);
      final route = Uri.base.fragment;
      final link = Uri.splitQueryString(route.startsWith('task=') ? route : '');
      await controller.start(deepLink: link['task']);
      if (_remember) {
        await const RovePlatformBridge().storeDeviceCredential(
          jsonEncode({'endpoint': endpoint, 'token': token}),
        );
        _savedEndpoint = endpoint;
      }
      _paired = null;
      if (!mounted) {
        controller.dispose();
        return;
      }
      final owned = controller;
      controller = null;
      core = null;
      transport = null;
      _token.clear();
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) =>
              LiveHome(controller: owned, onToggleTheme: widget.onToggleTheme),
        ),
      );
      if (mounted && !kIsWeb) _listen();
    } catch (e) {
      controller?.dispose();
      if (controller == null) {
        await core?.close();
        transport?.close();
      }
      if (mounted)
        setState(
          () => _error = e is ApiFailure && e.code == 'ticket_unavailable'
              ? '票据已使用、已过期或权限不符，请在电脑上重新生成。'
              : e.toString(),
        );
    } finally {
      if (mounted) setState(() => _connecting = false);
    }
  }

  @override
  void dispose() {
    if (!kIsWeb) _platform.listen(null);
    _endpoint.dispose();
    _token.dispose();
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), scheme = theme.colorScheme;
    final saved = _savedEndpoint != null && !_manual && _paired == null;
    final fields = _manual || _paired != null;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Rove'),
        actions: [
          IconButton(
            tooltip: '切换主题',
            onPressed: widget.onToggleTheme,
            icon: const Icon(Icons.contrast_rounded),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 16, 24, 42),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 430),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!fields) ...[
                    const Center(child: RoveMark(size: 76)),
                    const SizedBox(height: 24),
                  ],
                  Text(
                    fields ? '手动连接' : '接回你的工作',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.headlineLarge,
                  ),
                  const SizedBox(height: 28),
                  if (saved) ...[
                    Card(
                      child: ListTile(
                        leading: const RoveIconTile(Icons.computer_rounded),
                        title: const Text('我的电脑'),
                        subtitle: Text(
                          _savedEndpoint!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: Icon(
                          Icons.verified_user_outlined,
                          color: scheme.primary,
                        ),
                      ),
                    ),
                    const SizedBox(height: 20),
                  ],
                  if (fields) ...[
                    TextField(
                      controller: _endpoint,
                      enabled: !_busy,
                      onChanged: (_) => setState(() {
                        _paired = null;
                        _token.clear();
                      }),
                      keyboardType: TextInputType.url,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: '电脑服务地址',
                        hintText: 'https://rove.example.com',
                      ),
                    ),
                    const SizedBox(height: 16),
                    RoveSegmentedChoice<bool>(
                      values: const {false: '连接密钥', true: '配对票据'},
                      selected: _ticket,
                      onChanged: _busy
                          ? null
                          : (value) => setState(() {
                              if (_ticket != value) _token.clear();
                              _ticket = value;
                            }),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: _token,
                      enabled: !_busy,
                      obscureText: true,
                      autocorrect: false,
                      enableSuggestions: false,
                      decoration: InputDecoration(
                        labelText: _ticket
                            ? '一次性配对票据'
                            : _paired != null
                            ? '已配对，重试连接'
                            : _remember && _savedEndpoint == _endpoint.text
                            ? '使用已保存的密钥'
                            : '连接密钥',
                      ),
                      onSubmitted: (_) => _connect(),
                    ),
                    if (_ticket) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: _name,
                        enabled: !_busy,
                        decoration: const InputDecoration(labelText: '设备名称'),
                      ),
                    ],
                    if (!kIsWeb)
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        value: _remember,
                        onChanged: _busy || kIsWeb
                            ? null
                            : (value) =>
                                  setState(() => _remember = value == true),
                        title: const Text('在此设备安全保存连接'),
                        subtitle: const Text('仅保存在本机安全存储中。'),
                      ),
                    if (_savedEndpoint != null)
                      TextButton.icon(
                        onPressed: _busy ? null : _forget,
                        icon: const Icon(Icons.delete_outline),
                        label: const Text('清除本机保存的连接'),
                      ),
                    if (kIsWeb)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              Icons.lock_outline_rounded,
                              size: 16,
                              color: scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '连接密钥仅保留在本页面，关闭后自动清除。',
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                  if (_error != null)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: SelectableText(
                        _error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ),
                  if (fields || saved)
                    FilledButton.icon(
                      onPressed: _busy ? null : _connect,
                      icon: _connecting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.arrow_forward_rounded, size: 20),
                      label: Text(_connecting ? '正在连接…' : '连接工作台'),
                    ),

                  if (!kIsWeb) ...[
                    if (!fields && !saved)
                      FilledButton.icon(
                        onPressed: _busy ? null : () => _invite(),
                        icon: const Icon(Icons.qr_code_scanner_rounded),
                        label: const Text('扫码配对'),
                      )
                    else if (!fields) ...[
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: _busy ? null : () => _invite(),
                        icon: const Icon(Icons.qr_code_scanner_rounded),
                        label: const Text('扫码配对'),
                      ),
                    ],
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() {
                              _manual = !fields;
                              _paired = null;
                              _ticket = false;
                              _token.clear();
                              _error = null;
                              _endpoint.text =
                                  _savedEndpoint ??
                                  const String.fromEnvironment('ROVE_ENDPOINT');
                              _remember = _savedEndpoint != null;
                            }),
                      child: Text(
                        fields
                            ? '返回'
                            : saved
                            ? '管理连接'
                            : '手动连接',
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
