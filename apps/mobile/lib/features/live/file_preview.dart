import 'dart:convert';
import 'package:flutter/material.dart';
import '../../core/controller.dart';
import '../../core/attachments.dart';
import '../../design/widgets.dart';
import 'rich_content.dart';

class FilePreview extends StatefulWidget {
  const FilePreview({
    super.key,
    required this.controller,
    required this.taskId,
    required this.path,
    this.artifact,
  });
  final RoveController controller;
  final String path, taskId;
  final Json? artifact;
  @override
  State<FilePreview> createState() => _FilePreviewState();
}

class _FilePreviewState extends State<FilePreview> {
  RoveController get c => widget.controller;
  late final name = widget.path.split('/').last;
  late final ext = name.split('.').last.toLowerCase();
  late final image = const {'jpg', 'jpeg', 'png', 'webp', 'gif'}.contains(ext);
  late final md = const {'md', 'markdown', 'mdown'}.contains(ext);
  late final url = '/v1/tasks/${Uri.encodeComponent(widget.taskId)}';
  late Future<Json> data = _load();
  bool raw = false, saving = false;
  String? error;
  Json? exported;

  Future<Json> _load() async {
    final file = widget.artifact;
    if (file == null) {
      return c.transport.request(
        '$url/preview?${Uri(queryParameters: {'path': widget.path}).query}',
      );
    }
    if ((file['size'] as num? ?? 0) > 65536)
      throw StateError('产物超过 64 KiB，暂不支持文本预览');
    final bytes = await c.transport.raw(
      '/v1/files/${file['id']}/content',
      limit: 65536,
    );
    if (bytes.contains(0)) throw StateError('二进制文件暂不支持文本预览');
    return {'text': utf8.decode(bytes)};
  }

  Future<void> _save() async {
    if (saving) return;
    setState(() {
      saving = true;
      error = null;
    });
    try {
      final file = exported ??=
          widget.artifact ??
          await c.transport.request(
            '$url/artifacts/export',
            body: {'path': widget.path},
          );
      if (!mounted) return;
      final bytes = await c.transport.raw('/v1/files/${file['id']}/content');
      if (mounted) await saveDownload(bytes, name);
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      actions: [
        if (md)
          IconButton(
            tooltip: raw ? '阅读' : '源码',
            icon: Icon(raw ? Icons.article_outlined : Icons.code_rounded),
            onPressed: () => setState(() => raw = !raw),
          ),
        if (widget.artifact != null || c.control)
          IconButton(
            tooltip: '下载',
            icon: const Icon(Icons.download_outlined),
            onPressed: saving ? null : _save,
          ),
      ],
    ),
    body: SafeArea(
      child: RovePageWidth(
        maxWidth: 940,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (saving) const LinearProgressIndicator(),
            if (error != null) SelectableText(error!),
            Expanded(
              child: image
                  ? Center(
                      child: AuthImage(
                        transport: c.transport,
                        taskId: widget.taskId,
                        source: widget.artifact == null
                            ? widget.path
                            : 'artifact:${widget.artifact!['id']}',
                      ),
                    )
                  : FutureBuilder<Json>(
                      future: data,
                      builder: (context, snapshot) {
                        if (snapshot.hasError)
                          return Center(
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.all(24),
                              child: Column(
                                children: [
                                  SelectableText(snapshot.error.toString()),
                                  TextButton(
                                    onPressed: () =>
                                        setState(() => data = _load()),
                                    child: const Text('重新加载'),
                                  ),
                                ],
                              ),
                            ),
                          );
                        if (!snapshot.hasData)
                          return const Center(
                            child: CircularProgressIndicator(),
                          );
                        final text = field(snapshot.data!, 'text');
                        final lang = codeLanguage(ext);
                        if (text.isEmpty)
                          return const Center(child: Text('空文件'));
                        return ListView(
                          padding: const EdgeInsets.all(16),
                          children: [
                            if (snapshot.data!['truncated'] == true)
                              const Padding(
                                padding: EdgeInsets.only(bottom: 12),
                                child: Text('仅预览前 64 KiB'),
                              ),
                            if (md && !raw)
                              markdownContent(
                                context,
                                c,
                                widget.taskId,
                                text,
                                path: widget.path,
                              )
                            else if (lang == 'diff' || looksLikeDiff(text))
                              DiffBlock(text, fullPage: true)
                            else if (lang == 'plaintext' || raw)
                              SelectableText(
                                text,
                                style: const TextStyle(
                                  fontFamily: 'RoveMono',
                                  fontSize: 14,
                                  height: 1.55,
                                ),
                              )
                            else
                              CodeBlock(text, language: ext, fullPage: true),
                          ],
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    ),
  );
}
