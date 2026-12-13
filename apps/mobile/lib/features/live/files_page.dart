import 'package:flutter/material.dart';
import '../../core/controller.dart';
import '../../core/attachments.dart';
import '../../design/widgets.dart';
import 'file_preview.dart';

class FilesPage extends StatefulWidget {
  const FilesPage({super.key, required this.controller});
  final RoveController controller;
  @override
  State<FilesPage> createState() => _FilesPageState();
}

class _FilesPageState extends State<FilesPage> {
  String _path = '';
  String? _error;
  List<Json> _entries = [], _artifacts = [];
  bool _busy = false;
  RoveController get c => widget.controller;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load([String? path]) async {
    setState(() => _busy = true);
    try {
      final target = path ?? _path;
      final results = await Future.wait([
        c.transport.request(
          '/v1/tasks/${Uri.encodeComponent(c.selected!)}/files?${Uri(queryParameters: {'path': target}).query}',
        ),
        c.transport.request(
          '/v1/tasks/${Uri.encodeComponent(c.selected!)}/artifacts',
        ),
      ]);
      if (mounted)
        setState(() {
          _path = target;
          _entries = objects(results[0]['items']);
          _artifacts = objects(results[1]['items']);
          _error = null;
        });
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _download(Json file) async {
    try {
      final bytes = await c.transport.raw('/v1/files/${file['id']}/content');
      await saveDownload(bytes, field(file, 'name', 'artifact'));
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    }
  }

  Future<void> _preview(String path, {Json? artifact}) async {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => FilePreview(
          controller: c,
          taskId: c.selected!,
          path: path,
          artifact: artifact,
        ),
      ),
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('文件与产物'),
      actions: [
        IconButton(
          onPressed: _busy ? null : () => _load(),
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: RovePageWidth(
      maxWidth: 800,
      child: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_error != null) SelectableText(_error!),
          Card(
            child: Column(
              children: [
                ListTile(
                  leading: const RoveIconTile(Icons.folder_open_rounded),
                  title: const Text('工作区文件'),
                  subtitle: Text(_path.isEmpty ? '工作区根目录' : _path),
                ),
                if (_path.isNotEmpty)
                  Row(
                    children: [
                      if (_path.isNotEmpty)
                        IconButton(
                          tooltip: '上级目录',
                          onPressed: () => _load(
                            _path
                                .split('/')
                                .take(_path.split('/').length - 1)
                                .join('/'),
                          ),
                          icon: const Icon(Icons.arrow_upward),
                        ),
                      Expanded(
                        child: SelectableText(_path.isEmpty ? '工作区根目录' : _path),
                      ),
                    ],
                  ),
                if (_entries.isEmpty && !_busy && _error == null)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('此目录为空'),
                  ),
                for (final entry in _entries)
                  ListTile(
                    leading: RoveIconTile(
                      entry['directory'] == true
                          ? Icons.folder_outlined
                          : Icons.insert_drive_file_outlined,
                    ),
                    title: Text(field(entry, 'name')),
                    subtitle: entry['directory'] == true
                        ? null
                        : Text('${entry['size']} B'),
                    dense: true,
                    trailing: entry['directory'] == true
                        ? const Icon(Icons.chevron_right_rounded)
                        : null,
                    onTap: _busy
                        ? null
                        : () {
                            final path = [
                              if (_path.isNotEmpty) _path,
                              field(entry, 'name'),
                            ].join('/');
                            if (entry['directory'] == true) {
                              _load(path);
                            } else {
                              _preview(path);
                            }
                          },
                  ),
              ],
            ),
          ),
          const SizedBox(height: 24),
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 12),
            child: Text('固定产物', style: Theme.of(context).textTheme.titleMedium),
          ),
          if (_artifacts.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  '还没有固定产物',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
          for (final file in _artifacts)
            Card(
              child: ListTile(
                leading: const Icon(Icons.insert_drive_file_outlined),
                title: Text(field(file, 'name')),
                subtitle: Text('${file['size']} B · ${file['state']}'),
                trailing: Wrap(
                  children: [
                    if (file['state'] == 'ready')
                      IconButton(
                        tooltip: '下载',
                        onPressed: () => _download(file),
                        icon: const Icon(Icons.download),
                      ),
                    if (c.control &&
                        file['owner'] ==
                            (c.identity['admin'] == true
                                ? 'administrator'
                                : c.identity['id']))
                      IconButton(
                        tooltip: '移除未引用文件',
                        onPressed: () async {
                          try {
                            await c.transport.request(
                              '/v1/files/${file['id']}/cancel',
                              body: {},
                            );
                            await _load();
                          } catch (e) {
                            setState(() => _error = e.toString());
                          }
                        },
                        icon: const Icon(Icons.delete_outline),
                      ),
                  ],
                ),
                onTap: file['state'] == 'ready'
                    ? () => _preview(field(file, 'name'), artifact: file)
                    : null,
              ),
            ),
        ],
      ),
    ),
  );
}
