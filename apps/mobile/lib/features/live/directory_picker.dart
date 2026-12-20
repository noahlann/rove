import 'package:flutter/material.dart';
import '../../core/controller.dart';

Json initialDirectory(RoveController controller) =>
    objects(controller.workbench['workspaces']).firstOrNull ??
    {'name': '选择电脑目录', 'path': '/'};

Future<Json?> pickDirectory(
  BuildContext context,
  RoveController controller,
  Json current,
) => showModalBottomSheet<Json>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (_) => DirectoryPicker(controller: controller, current: current),
);

class DirectoryPicker extends StatefulWidget {
  const DirectoryPicker({
    super.key,
    required this.controller,
    required this.current,
  });
  final RoveController controller;
  final Json current;

  @override
  State<DirectoryPicker> createState() => _DirectoryPickerState();
}

class _DirectoryPickerState extends State<DirectoryPicker> {
  RoveController get c => widget.controller;
  List<Json> get roots => objects(c.workbench['workspaces']);
  String? directory;
  List<Json> children = [];
  bool busy = false, truncated = false;
  String? error;
  String get path => directory ?? field(widget.current, 'path', '/');

  Future<void> _open(String? target, {bool refresh = false}) async {
    if (busy) return;
    setState(() {
      directory = target;
      children = [];
      truncated = false;
      busy = true;
      error = null;
    });
    try {
      if (target == null) {
        if (refresh) await c.refresh();
      } else {
        final page = await c.transport.request(
          Uri(
            path: '/v1/workspaces/directories',
            queryParameters: {'path': target.substring(1)},
          ).toString(),
        );
        children = objects(page['items']);
        truncated = page['truncated'] == true;
      }
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void _up() {
    if (path == '/') {
      _open(null);
    } else {
      final slash = path.lastIndexOf('/');
      _open(slash <= 0 ? '/' : path.substring(0, slash));
    }
  }

  Future<void> _manual() async {
    var value = path;
    final input = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('指定目录'),
        content: TextFormField(
          initialValue: value,
          autofocus: true,
          autocorrect: false,
          onChanged: (s) => value = s,
          decoration: const InputDecoration(labelText: '电脑上的绝对路径'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, value.trim()),
            child: const Text('使用此目录'),
          ),
        ],
      ),
    );
    if (mounted && input != null) _choose(input);
  }

  void _choose(String input) {
    if (!input.startsWith('/') || input.split('/').contains('..')) {
      setState(() => error = '请输入不含 .. 的电脑绝对路径');
      return;
    }
    final target =
        '/${input.split('/').where((s) => s.isNotEmpty && s != '.').join('/')}';
    final known = roots.where((w) => w['path'] == target).firstOrNull;
    Navigator.pop(
      context,
      known ??
          <String, dynamic>{
            'id': 'dir:$target',
            'path': target,
            'name': target == '/' ? '/' : target.split('/').last,
          },
    );
  }

  @override
  Widget build(BuildContext context) {
    final atTop = directory == null;
    final entries = atTop
        ? [
            <String, dynamic>{'name': '文件系统', 'path': '/'},
            if (widget.current['id'] != null &&
                path != '/' &&
                !roots.any((w) => w['path'] == path))
              widget.current,
            ...roots.where((w) => w['path'] != '/'),
          ]
        : children;
    return PopScope(
      canPop: atTop,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !busy) _up();
      },
      child: SafeArea(
        child: FractionallySizedBox(
          heightFactor: .8,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  if (!atTop)
                    IconButton(
                      tooltip: '上一级',
                      onPressed: busy ? null : _up,
                      icon: const Icon(Icons.arrow_back),
                    )
                  else
                    const SizedBox(width: 20),
                  Expanded(
                    child: Text(
                      atTop ? '电脑目录' : path,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '指定目录',
                    onPressed: busy ? null : _manual,
                    icon: const Icon(Icons.edit_outlined),
                  ),
                  IconButton(
                    tooltip: '刷新电脑目录',
                    onPressed: busy
                        ? null
                        : () => _open(directory, refresh: true),
                    icon: const Icon(Icons.refresh),
                  ),
                ],
              ),
              if (busy) const LinearProgressIndicator(),
              if (error != null || truncated || (!busy && entries.isEmpty))
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    error ??
                        (truncated ? '仅检查前 512 项，可点铅笔输入完整路径' : '没有可浏览的子目录'),
                    style: TextStyle(
                      color: error == null
                          ? null
                          : Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              Expanded(
                child: ListView.builder(
                  key: ValueKey((atTop, path)),
                  itemCount: entries.length,
                  itemBuilder: (_, index) {
                    final entry = entries[index];
                    final name = field(entry, 'name');
                    return ListTile(
                      leading: const Icon(Icons.folder_outlined),
                      title: Text(name),
                      subtitle: atTop ? Text(field(entry, 'path')) : null,
                      trailing: const Icon(Icons.chevron_right),
                      onTap: busy
                          ? null
                          : () => atTop
                                ? _open(field(entry, 'path'))
                                : _open(path == '/' ? '/$name' : '$path/$name'),
                    );
                  },
                ),
              ),
              if (!atTop)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: FilledButton(
                    onPressed: busy || error != null
                        ? null
                        : () => _choose(path),
                    child: const Text('使用此目录'),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
