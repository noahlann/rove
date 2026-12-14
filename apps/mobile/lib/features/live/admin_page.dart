import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/controller.dart';
import '../../design/widgets.dart';

class AdministrationPage extends StatefulWidget {
  const AdministrationPage({super.key, required this.controller});
  final RoveController controller;
  @override
  State<AdministrationPage> createState() => _AdministrationPageState();
}

class _AdministrationPageState extends State<AdministrationPage> {
  RoveController get c => widget.controller;
  List<Json> _devices = [];
  String? _cursor, _next;
  bool _loading = false;
  String? _result;
  bool _busy = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load([String? cursor]) async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      final page = await c.transport.request(
        Uri(
          path: '/v1/devices',
          queryParameters: cursor == null ? null : {'cursor': cursor},
        ).toString(),
      );
      if (mounted)
        setState(() {
          _cursor = cursor;
          _next = page['next_cursor'] as String?;
          _devices = objects(page['items']);
        });
    } catch (e) {
      if (mounted) setState(() => _result = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<bool> _confirm(String title, String text) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(text),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认'),
            ),
          ],
        ),
      ) ==
      true;
  Future<void> _ticket() async {
    await showDialog<void>(context: context, builder: (_) => _TicketDialog(c));
    if (mounted) await _load();
  }

  Future<void> _workspace() async {
    final name = TextEditingController(), path = TextEditingController();
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('添加电脑上的工作区'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: name,
              decoration: const InputDecoration(labelText: '名称'),
            ),
            TextField(
              controller: path,
              decoration: const InputDecoration(labelText: '电脑上的绝对路径'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    final fields = {'name': name.text, 'path': path.text};
    name.dispose();
    path.dispose();
    if (yes != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await c.transport.request('/v1/workspaces', body: fields);
      await c.refresh();
      if (mounted) setState(() => _result = '工作区已添加');
    } catch (e) {
      if (mounted) setState(() => _result = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('工作区与设备')),
    body: RovePageWidth(
      maxWidth: 800,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_result != null) SelectableText(_result!),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 12),
            child: Text(
              '电脑工作区',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          Card(
            child: Column(
              children: [
                for (final workspace in objects(c.workbench['workspaces']))
                  ListTile(
                    leading: const RoveIconTile(Icons.folder_open_rounded),
                    title: Text(field(workspace, 'name')),
                    subtitle: SelectableText(field(workspace, 'path')),
                    trailing: IconButton(
                      tooltip: '移除工作区配置',
                      onPressed: _busy
                          ? null
                          : () async {
                              if (!await _confirm(
                                '移除工作区配置',
                                '只移除 Rove 中的路径配置，电脑文件和 Agent 仍保留。',
                              ))
                                return;
                              try {
                                await c.transport.request(
                                  '/v1/workspaces',
                                  body: {
                                    'name': '',
                                    'path': workspace['path'],
                                    'remove': true,
                                  },
                                );
                                await c.refresh();
                                if (mounted) setState(() {});
                              } catch (e) {
                                if (mounted)
                                  setState(() => _result = e.toString());
                              }
                            },
                      icon: const Icon(Icons.remove_circle_outline),
                    ),
                  ),
                TextButton.icon(
                  onPressed: _busy ? null : _workspace,
                  icon: const Icon(Icons.add),
                  label: const Text('添加工作区'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 12),
            child: Text(
              '已配对设备',
              style: Theme.of(context).textTheme.titleMedium,
            ),
          ),
          Card(
            child: Column(
              children: [
                if (_devices.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('还没有配对设备'),
                  ),
                for (final device in _devices)
                  ListTile(
                    leading: const RoveIconTile(Icons.smartphone_rounded),
                    title: Text(field(device, 'name')),
                    subtitle: Text(
                      '${device['scope'] == 'control' ? '查看并操作' : '仅查看'} · ${device['revoked_at_ms'] == null ? '授权有效' : '已撤销'}',
                    ),
                    trailing: device['revoked_at_ms'] != null
                        ? null
                        : TextButton(
                            onPressed: () async {
                              if (!await _confirm(
                                '撤销设备授权',
                                '此设备将断开连接，电脑上的执行继续运行。',
                              ))
                                return;
                              try {
                                await c.transport.request(
                                  '/v1/devices/${Uri.encodeComponent(field(device, 'id'))}/revoke',
                                  body: {},
                                );
                                if (mounted) await _load(_cursor);
                              } catch (e) {
                                if (mounted)
                                  setState(() => _result = e.toString());
                              }
                            },
                            child: const Text('撤销'),
                          ),
                  ),
                if (_loading) const LinearProgressIndicator(),
                if (_cursor != null || _next != null)
                  Wrap(
                    children: [
                      if (_cursor != null)
                        TextButton(
                          onPressed: _loading ? null : () => _load(),
                          child: const Text('最新设备'),
                        ),
                      if (_next != null)
                        TextButton(
                          onPressed: _loading ? null : () => _load(_next),
                          child: const Text('更早的设备'),
                        ),
                    ],
                  ),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: FilledButton.tonal(
                    onPressed: _ticket,
                    child: const Text('配对新设备'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

class _TicketDialog extends StatefulWidget {
  const _TicketDialog(this.controller);
  final RoveController controller;
  @override
  State<_TicketDialog> createState() => _TicketState();
}

class _TicketState extends State<_TicketDialog> {
  late final address = TextEditingController(
    text: widget.controller.transport.base.origin,
  );
  String scope = 'read', result = '', message = '';
  List<String> rows = [];
  Timer? timer;
  bool busy = false;

  @override
  void dispose() {
    timer?.cancel();
    address.dispose();
    super.dispose();
  }

  Future<void> issue() async {
    setState(() {
      busy = true;
      message = '';
    });
    try {
      if (result.isNotEmpty) {
        await Clipboard.setData(ClipboardData(text: result));
        if (mounted) setState(() => message = '已复制票据。');
        return;
      }
      final endpoint = address.text.trim();
      final ticket = await widget.controller.transport.request(
        '/v1/pairing/tickets',
        body: {'scope': scope, if (endpoint.isNotEmpty) 'endpoint': endpoint},
      );
      if (!mounted) return;
      final expiry = DateTime.fromMillisecondsSinceEpoch(
        ticket['expires_at_ms'] as int,
      );
      setState(() {
        rows = (ticket['qr_rows'] as List? ?? []).cast<String>();
        result = field(ticket, 'ticket');
        message = '单次有效至 ${TimeOfDay.fromDateTime(expiry).format(context)}';
      });
      timer = Timer(
        expiry.difference(DateTime.now()),
        () => setState(() {
          result = '';
          rows = [];
          message = '配对码已过期，请重新生成。';
        }),
      );
    } catch (e) {
      if (mounted) setState(() => message = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final editable = !busy && result.isEmpty;
    return AlertDialog(
      scrollable: true,
      title: const Text('配对新设备'),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DropdownButton<String>(
              value: scope,
              items: const [
                DropdownMenuItem(value: 'read', child: Text('仅查看')),
                DropdownMenuItem(value: 'control', child: Text('查看并操作')),
              ],
              onChanged: editable
                  ? (value) => setState(() => scope = value!)
                  : null,
            ),
            TextField(
              controller: address,
              enabled: editable,
              onChanged: (_) => setState(() {}),
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '手机可达的服务地址',
                hintText: '留空仅生成票据',
              ),
            ),
            if ([
              '127.0.0.1',
              'localhost',
              '::1',
            ].contains(Uri.tryParse(address.text)?.host))
              const Text('回环地址仅限本机或已转发的模拟器。'),
            if (rows.isNotEmpty)
              Semantics(
                label: '一次性配对二维码',
                image: true,
                child: AspectRatio(
                  aspectRatio: 1,
                  child: CustomPaint(painter: _Qr(rows)),
                ),
              ),
            if (result.isNotEmpty && rows.isEmpty) SelectableText(result),
            Text(message.isEmpty ? '仅限本人设备，5 分钟内有效。' : message),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: busy ? null : issue,
          child: Text(result.isEmpty ? '生成配对码' : '复制票据'),
        ),
      ],
    );
  }
}

class _Qr extends CustomPainter {
  const _Qr(this.rows);
  final List<String> rows;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..isAntiAlias = false;
    canvas.drawRect(Offset.zero & size, Paint()..color = Colors.white);
    final step = (size.shortestSide / (rows.length + 8)).floorToDouble();
    final inset = (size.shortestSide - step * (rows.length + 8)) / 2;
    canvas.translate(inset, inset);
    for (int y = 0; y < rows.length; y++) {
      for (int x = 0; x < rows.length; x++) {
        if (rows[y][x] == '1')
          canvas.drawRect(
            Rect.fromLTWH((x + 4) * step, (y + 4) * step, step, step),
            paint,
          );
      }
    }
  }

  @override
  bool shouldRepaint(_Qr oldDelegate) => oldDelegate.rows != rows;
}
