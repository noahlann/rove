import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import '../../core/controller.dart';
import '../../core/machines.dart';
import '../../domain/view_models.dart';
import '../../core/pairing.dart';
import '../../core/projection.dart';
import '../../core/transport.dart';
import '../../native/platform_bridge.dart';
import '../../design/widgets.dart';
import 'home.dart';
import 'machine_picker.dart';

class ConnectionPage extends StatefulWidget {
  const ConnectionPage({super.key, required this.onToggleTheme, this.addTo});
  final MachineFleet? addTo;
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
  bool _manual = kIsWeb, _saving = false;
  bool _connecting = false,
      _inviting = false,
      _ticket = false,
      _remember = false;
  bool get _busy => _connecting || _inviting || _saving;
  String? _savedEndpoint;
  MachineBook _book = MachineBook();
  Object? _launch;
  bool _storageReady = false;
  ({String endpoint, String token})? _paired;
  String? _error;
  static const _platform = RovePlatformBridge();

  void _listen() {
    _platform.listen((event) async {
      if (event == 'pairingAvailable' && mounted && !_busy) {
        await _invite(emulator: true);
      }
      if (event == 'launchAvailable' && mounted && !_busy) await _launchSaved();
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
                  decoration: const InputDecoration(labelText: '本机名称（显示在电脑上）'),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('安全保存连接'),
                  value: remember,
                  onChanged: (value) => update(() => remember = value == true),
                ),
                if (remember && _book.entries.isNotEmpty)
                  const Text('其他电脑的配对将保留。'),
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
      if (_name.text.trim().isEmpty) throw const FormatException('请填写本机名称后重试。');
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
    if (widget.addTo != null) {
      _book = widget.addTo!.book;
      _storageReady = true;
      _endpoint.clear();
      _remember = true;
    } else if (!kIsWeb) {
      _listen();
      _restore();
    }
  }

  Future<void> _launchSaved() async {
    if (_busy || !_storageReady || _book.entries.isEmpty) return;
    try {
      _launch ??= await _platform.consumeLaunchRequest();
      if (!mounted || _launch == null || _busy) return;
      final id = switch (_launch) {
        PushRoute link => link.machine,
        RequestLink link => link.machineId,
        _ => '',
      };
      final p = _book.byId(id) ?? _book.byId('');
      if (p == null) throw StateError('通知所属电脑不在本机，请先配对');
      _choose(p);
      await _openSaved();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  void _choose(MachineProfile p) {
    setState(() {
      _endpoint.text = _savedEndpoint = p.endpoint;
      _remember = true;
      _ticket = false;
      _manual = false;
      _paired = null;
      _token.clear();
      _error = null;
    });
  }

  Future<void> _restore() async {
    try {
      final encoded = await const RovePlatformBridge().readDeviceCredential();
      _book = MachineBook.decode(encoded);
      _storageReady = true;
      if (encoded != null && mounted && !_busy && _token.text.isEmpty) {
        if (_book.primary != null) _choose(_book.primary!);
        if (await const RovePlatformBridge().hasLaunchRequest() &&
            mounted &&
            !_busy &&
            !_ticket &&
            _token.text.isEmpty)
          await _launchSaved();
      }
    } catch (error) {
      if (mounted) setState(() => _error = '读取系统安全存储失败：$error');
    }
    if (mounted && !_busy && _error == null) await _invite(emulator: true);
  }

  Future<void> _rename(MachineProfile profile) async {
    final book = _book;
    final alias = await editMachineAlias(context, profile, book);
    if (!mounted || alias == null || _busy || book != _book) return;
    final next = book.withProfile(profile.withAlias(alias));
    try {
      setState(() => _saving = true);
      await next.save();
      if (mounted)
        setState(() {
          _book = next;
          _error = null;
        });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _forget(MachineProfile profile) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清除本机保存的连接？'),
        content: Text('${profile.name}\n${profile.endpoint}\n电脑上的设备授权将保留。'),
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
    if (!mounted ||
        confirmed != true ||
        _busy ||
        !_book.entries.contains(profile))
      return;
    try {
      setState(() => _saving = true);
      final next = _book.without(profile.endpoint);
      await next.save();
      _book = next;
      if (mounted)
        setState(() {
          _savedEndpoint = next.primary?.endpoint;
          _remember = _savedEndpoint != null;
          _endpoint.text = _savedEndpoint ?? '';
          _paired = null;
          _error = null;
          _token.clear();
        });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _openSaved({MachineProfile? only}) async {
    if (_busy || !_storageReady) return;
    setState(() {
      _connecting = true;
      _error = null;
    });
    final machines = MachineFleet(_book);
    var entered = false;
    try {
      final desired =
          only ??
          (_launch == null && _book.preferred.isNotEmpty
              ? _book.primary
              : null);
      final RoveController owned;
      if (only != null) {
        owned = await machines.ensure(only);
      } else {
        final available = machines.firstAvailable(
          priority: _book.byEndpoint(_savedEndpoint ?? ''),
        );
        // A combined view may enter as soon as any computer authenticates.
        final first = await available;
        if (desired != null &&
            machines.find(desired.id) == null &&
            machines.connecting(desired)) {
          try {
            await machines.ensure(desired).timeout(const Duration(seconds: 1));
          } catch (_) {
            // A late connection will join the aggregate without stealing focus.
          }
        }
        owned = machines.find(desired?.id ?? '') ?? first;
      }
      if (!mounted) return;
      entered = true;
      await _enter(owned, machines, desired: desired);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (!entered) machines.dispose();
      if (mounted) setState(() => _connecting = false);
    }
  }

  Future<void> _enter(
    RoveController owned,
    MachineFleet? machines, {
    MachineProfile? desired,
  }) async {
    final launch = _launch;
    _launch = null;
    _token.clear();
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => LiveHome(
          controller: owned,
          onToggleTheme: widget.onToggleTheme,
          fleet: machines,
          launch: launch,
          preferred: desired?.id,
          addMachine: machines == null
              ? null
              : (ctx) => Navigator.push<RoveController>(
                  ctx,
                  MaterialPageRoute(
                    builder: (_) => ConnectionPage(
                      onToggleTheme: widget.onToggleTheme,
                      addTo: machines,
                    ),
                  ),
                ),
        ),
      ),
    );
    if (mounted && machines != null) {
      _book = machines.book;
      _savedEndpoint = _book.primary?.endpoint;
      _remember = _savedEndpoint != null;
      _endpoint.text = _savedEndpoint ?? '';
      _listen();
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
      final endpoint = _endpoint.text.trim();
      final prior = (widget.addTo?.book ?? _book).byEndpoint(endpoint);
      if (_remember && !_storageReady) throw StateError('安全存储未就绪，无法保存新连接');
      if (widget.addTo != null &&
          prior != null &&
          (widget.addTo!.find(prior.id) != null ||
              widget.addTo!.connecting(prior))) {
        throw StateError('该地址已连接，请直接切换电脑');
      }
      if (!_ticket && token.isEmpty && _paired?.endpoint == endpoint)
        token = _paired!.token;
      if (!_ticket && token.isEmpty && _remember) {
        token = prior?.token ?? '';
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
      await controller.start(
        deepLink: link['task'],
        expectedMachine: prior?.id,
      );
      if (!mounted) {
        controller.dispose();
        return;
      }
      final machineId = field(controller.identity, 'machine_id');
      if (machineId.isEmpty) throw StateError('请升级电脑服务后重试，缺少电脑身份');
      final fleet = widget.addTo;
      if (fleet?.find(machineId) != null) throw StateError('这台电脑已经连接');
      if (_remember) {
        final current = fleet?.book ?? _book;
        final previous = current.byId(machineId) ?? prior;
        final next = current.withProfile(
          MachineProfile(
            machineId,
            endpoint,
            token,
            alias: previous?.alias ?? '',
            machineName: previous?.machineName ?? '',
          ).authenticated(controller.identity),
        );
        if (fleet != null) {
          await fleet.replaceBook(next);
        } else {
          await next.save();
        }
        _book = next;
        _savedEndpoint = endpoint;
      }
      _paired = null;
      if (!mounted) {
        controller.dispose();
        return;
      }
      final owned = controller;
      if (fleet != null) {
        final route = ModalRoute.of(context);
        if (route == null || !route.isActive) {
          owned.dispose();
          return;
        }
        fleet.attach(owned);
        if (route.isCurrent) {
          Navigator.pop(context, owned);
        } else {
          Navigator.of(context).removeRoute(route);
        }
        return;
      }
      final machines = kIsWeb ? null : MachineFleet(_book);
      machines?.attach(owned);
      controller = null;
      core = null;
      transport = null;
      await _enter(owned, machines, desired: _book.byId(machineId));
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
    if (!kIsWeb && widget.addTo == null) _platform.listen(null);
    _endpoint.dispose();
    _token.dispose();
    _name.dispose();
    super.dispose();
  }

  void _toggleManual() {
    setState(() {
      _manual = !_manual && _paired == null;
      _paired = null;
      _ticket = false;
      _token.clear();
      _error = null;
      _endpoint.text =
          _savedEndpoint ?? const String.fromEnvironment('ROVE_ENDPOINT');
      _remember = widget.addTo != null || _savedEndpoint != null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), scheme = theme.colorScheme;
    final saved = _savedEndpoint != null && !_manual && _paired == null;
    final fields = _manual || _paired != null;
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            if (saved) ...[const RoveMark(size: 30), const SizedBox(width: 6)],
            const Text('Rove'),
          ],
        ),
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
        child: Align(
          alignment: saved ? const Alignment(0, -0.28) : Alignment.center,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 430),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!fields && !saved) ...[
                    const Center(child: RoveMark(size: 76)),
                    const SizedBox(height: 24),
                  ],
                  Text(
                    fields
                        ? '手动连接'
                        : saved
                        ? '我的电脑'
                        : widget.addTo != null
                        ? '添加电脑'
                        : '接回你的工作',
                    textAlign: saved ? TextAlign.start : TextAlign.center,
                    style: theme.textTheme.headlineLarge,
                  ),
                  SizedBox(height: saved ? 20 : 28),
                  if (saved) ...[
                    Card(
                      clipBehavior: Clip.antiAlias,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: MediaQuery.sizeOf(context).height * .43,
                        ),
                        child: ListView.separated(
                          primary: false,
                          shrinkWrap: true,
                          itemCount: _book.entries.length,
                          separatorBuilder: (_, _) =>
                              const Divider(indent: 68, endIndent: 16),
                          itemBuilder: (_, i) {
                            final profile = _book.entries[i];
                            return MachineTile(
                              key: ValueKey(profile.endpoint),
                              profile: profile,
                              label: _book.label(profile),
                              preferred:
                                  profile.id.isNotEmpty &&
                                  profile.id == _book.preferred,
                              onTap: _busy
                                  ? null
                                  : () {
                                      _choose(profile);
                                      _openSaved(only: profile);
                                    },
                              trailing: PopupMenuButton<String>(
                                tooltip: '管理 ${_book.label(profile)}',
                                enabled: !_busy,
                                onSelected: (action) => action == 'name'
                                    ? _rename(profile)
                                    : _forget(profile),
                                itemBuilder: (_) => const [
                                  PopupMenuItem(
                                    value: 'name',
                                    child: Text('修改备注'),
                                  ),
                                  PopupMenuItem(
                                    value: 'remove',
                                    child: Text('移除电脑'),
                                  ),
                                ],
                              ),
                            );
                          },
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
                        decoration: const InputDecoration(
                          labelText: '本机名称（显示在电脑上）',
                        ),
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
                      onPressed: _busy
                          ? null
                          : saved
                          ? () => _openSaved()
                          : _connect,
                      icon: _connecting
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.arrow_forward_rounded, size: 20),
                      label: Text(
                        _connecting
                            ? '正在连接…'
                            : saved && _book.entries.length > 1
                            ? '连接全部电脑'
                            : '连接工作台',
                      ),
                    ),

                  if (!kIsWeb) ...[
                    const SizedBox(height: 12),
                    if (saved)
                      Wrap(
                        alignment: WrapAlignment.spaceEvenly,
                        children: [
                          TextButton.icon(
                            onPressed: _busy ? null : () => _invite(),
                            icon: const Icon(
                              Icons.qr_code_scanner_rounded,
                              size: 18,
                            ),
                            label: const Text('扫码配对'),
                          ),
                          TextButton.icon(
                            onPressed: _busy ? null : _toggleManual,
                            icon: const Icon(Icons.keyboard_outlined, size: 18),
                            label: const Text('手动连接'),
                          ),
                        ],
                      )
                    else ...[
                      if (!fields)
                        FilledButton.icon(
                          onPressed: _busy ? null : () => _invite(),
                          icon: const Icon(Icons.qr_code_scanner_rounded),
                          label: const Text('扫码配对'),
                        ),
                      TextButton(
                        onPressed: _busy ? null : _toggleManual,
                        child: Text(fields ? '返回' : '手动连接'),
                      ),
                    ],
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
