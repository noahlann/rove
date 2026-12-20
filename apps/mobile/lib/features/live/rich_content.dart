import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import '../../core/controller.dart';
import '../../core/transport.dart';
import '../../design/widgets.dart';
import 'file_preview.dart';
import 'image_viewer.dart';
import 'question_reply.dart';

import 'source_view.dart';
export 'source_view.dart';

class CodeBuilder extends MarkdownElementBuilder {
  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) {
    final code = element.children?.whereType<md.Element>().firstOrNull;
    final language = (code?.attributes['class'] ?? '')
        .replaceFirst('language-', '')
        .trim()
        .toLowerCase();
    final text = element.textContent;
    return codeLanguage(language) == 'diff' || looksLikeDiff(text)
        ? DiffBlock(text)
        : CodeBlock(text, language: language);
  }
}

class AuthImage extends StatefulWidget {
  const AuthImage({
    super.key,
    required this.transport,
    required this.taskId,
    required this.source,
  });
  final RoveTransport transport;
  final String taskId, source;
  @override
  State<AuthImage> createState() => _AuthImageState();
}

class _AuthImageState extends State<AuthImage> {
  static const _loading = SizedBox(
    height: 96,
    child: Center(child: Icon(Icons.image_outlined, semanticLabel: '正在加载图片')),
  );
  late Future<Uint8List> _bytes = _load();
  Future<Uint8List> _load() async {
    final source = widget.source;
    if (source.startsWith('//') ||
        RegExp(r'^https?:', caseSensitive: false).hasMatch(source))
      throw StateError('外站图片：$source');
    return widget.transport.raw(
      source.startsWith('artifact:')
          ? '/v1/files/${Uri.encodeComponent(source.substring(9))}/content'
          : '/v1/tasks/${Uri.encodeComponent(widget.taskId)}/media?${Uri(queryParameters: {'path': source}).query}',
    );
  }

  @override
  void didUpdateWidget(covariant AuthImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source ||
        oldWidget.taskId != widget.taskId ||
        oldWidget.transport != widget.transport)
      _bytes = _load();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: _bytes,
    builder: (context, snapshot) {
      if (snapshot.hasError)
        return LayoutBuilder(
          builder: (ctx, box) {
            if (box.maxHeight < 100)
              return IconButton(
                tooltip: '重新加载图片',
                onPressed: () => setState(() => _bytes = _load()),
                icon: const Icon(Icons.broken_image_outlined),
              );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(snapshot.error.toString()),
                TextButton(
                  onPressed: () => setState(() => _bytes = _load()),
                  child: const Text('重新加载图片'),
                ),
              ],
            );
          },
        );
      if (!snapshot.hasData) return _loading;
      return InkWell(
        onTap: () => openImageViewer(context, snapshot.data!),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720, maxHeight: 360),
          child: Image(
            image: ResizeImage(
              MemoryImage(snapshot.data!),
              width: 1200,
              height: 1200,
              policy: ResizeImagePolicy.fit,
            ),
            fit: BoxFit.contain,
            frameBuilder: (_, child, frame, _) =>
                frame == null ? _loading : child,
            errorBuilder: (_, error, stack) => Text('图片无法解码：$error'),
          ),
        ),
      );
    },
  );
}

bool isTool(Json item) => const {
  'command',
  'file',
  'tool',
  'progress',
  'subagent',
  'notice',
}.contains(item['kind']);

String commandSummary(Json item) {
  final command = field(item, 'command')
      .replaceFirst(RegExp(r'^(?:/[^ ]*/)?(?:ba|z)?sh -[a-z]+ +'), '')
      .replaceFirst(RegExp(r'''^["']'''), '')
      .trimLeft();
  final newline = command.indexOf('\n');
  if (command.length <= 56 && newline < 0) return command;
  final first = newline < 0 ? command : command.substring(0, newline);
  return '${String.fromCharCodes(first.runes.take(52))}…';
}

bool toolFailed(Json item) =>
    item['status'] == 'failed' ||
    (item['exit_code'] != null && item['exit_code'] != 0);

List<List<String>> messageRows(
  RoveController c, {
  bool Function(String)? keepSingle,
}) => groupMessages(
  c.itemIds,
  (id) => c.items[id]!.value,
  keepSingle: keepSingle,
);

List<List<String>> groupMessages(
  Iterable<String> ids,
  Json Function(String) item, {
  bool Function(String)? keepSingle,
}) {
  final rows = <List<String>>[];
  bool grouping = false;
  for (final id in ids) {
    final tool = isTool(item(id));
    if (tool && grouping) {
      rows.last.add(id);
    } else {
      rows.add([id]);
    }
    grouping = tool && !(rows.last.length == 1 && keepSingle?.call(id) == true);
  }
  return rows;
}

class MessageRow extends StatelessWidget {
  const MessageRow(
    this.controller,
    this.ids, {
    super.key,
    this.history,
    this.onToggle,
    this.expanded = false,
  });
  final VoidCallback? onToggle;
  final bool expanded;
  final RoveController controller;
  final List<String> ids;
  final Map<String, Json>? history;
  Widget _item(String id) => history != null
      ? RichMessage(controller: controller, item: history![id]!)
      : ValueListenableBuilder<Json>(
          key: ValueKey(id),
          valueListenable: controller.items[id]!,
          builder: (context, item, _) =>
              RichMessage(controller: controller, item: item),
        );
  @override
  Widget build(BuildContext context) {
    if (ids.length == 1) return _item(ids.first);
    final live = history == null
        ? ids.map((id) => controller.items[id]!).toList()
        : null;
    return ListenableBuilder(
      listenable: Listenable.merge(live ?? const []),
      builder: (context, _) {
        final items =
            live?.map((item) => item.value) ?? ids.map((id) => history![id]!);
        final failed = items.where(toolFailed).length;
        final running = items.any(
          (entry) => const {
            'running',
            'inProgress',
            'starting',
          }.contains(entry['status']),
        );
        final files = items.where((entry) => entry['kind'] == 'file').length;
        final color = failed > 0
            ? Theme.of(context).colorScheme.error
            : running
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.onSurfaceVariant;
        return ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 6),
          minTileHeight: 48,
          dense: true,
          onTap:
              onToggle ??
              () => _showTools(
                context,
                '执行记录',
                ListenableBuilder(
                  listenable: controller,
                  builder: (context, _) => ListView.builder(
                    shrinkWrap: true,
                    itemCount: ids.length,
                    itemBuilder: (ctx, i) =>
                        history != null || controller.items.containsKey(ids[i])
                        ? _item(ids[i])
                        : const SizedBox.shrink(),
                  ),
                ),
              ),
          trailing: Icon(
            expanded
                ? Icons.keyboard_arrow_up_rounded
                : Icons.keyboard_arrow_down_rounded,
            size: 18,
          ),
          leading: Icon(
            failed > 0
                ? Icons.error_outline_rounded
                : running
                ? Icons.pending_outlined
                : Icons.check_circle_outline_rounded,
            color: color,
            size: 18,
          ),
          title: Text(
            [
              running ? '执行中' : '执行记录',
              '${ids.length} 项',
              if (files > 0) '$files 项修改',
              if (failed > 0) '$failed 项失败',
            ].join(' · '),
            style: TextStyle(fontSize: 13, color: color),
          ),
        );
      },
    );
  }
}

String? localLink(String href, {String? path}) {
  if (href.isEmpty ||
      href.length > 2048 ||
      href.startsWith('//') ||
      href.contains('\\'))
    return null;
  try {
    final uri = Uri.parse(href);
    if (!const {'', 'file', 'sandbox'}.contains(uri.scheme) ||
        uri.authority.isNotEmpty ||
        uri.path.isEmpty)
      return null;
    final value = path == null || uri.hasScheme || uri.path.startsWith('/')
        ? uri
        : Uri(path: path).resolveUri(uri);
    final target = Uri.decodeComponent(
      value.path,
    ).replaceFirst(RegExp(r':\d+(?::\d+)?$'), '');
    if (target.isEmpty ||
        target.startsWith('//') ||
        target.contains('\\') ||
        target.contains('\x00') ||
        target.split('/').contains('..'))
      return null;
    return target;
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
}

String imageSource(Uri uri, String? path) {
  if (uri.hasScheme || uri.hasAuthority) return uri.toString();
  final value = path == null || uri.path.startsWith('/')
      ? uri
      : Uri(path: path).resolveUri(uri);
  return Uri.decodeComponent(value.path);
}

Widget markdownContent(
  BuildContext context,
  RoveController controller,
  String taskId,
  String text, {
  String? path,
}) => MarkdownBody(
  data: text,
  selectable: true,
  extensionSet: md.ExtensionSet.gitHubFlavored,
  styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context)).copyWith(
    p: Theme.of(context).textTheme.bodyLarge,
    pPadding: const EdgeInsets.only(bottom: 5),
    h1: Theme.of(
      context,
    ).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700),
    h2: Theme.of(context).textTheme.titleLarge,
    h3: Theme.of(context).textTheme.titleMedium,
    blockSpacing: 10,
    tableBorder: TableBorder.all(
      color: Theme.of(context).colorScheme.outlineVariant,
      width: .7,
    ),
    tableCellsPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    blockquoteDecoration: BoxDecoration(
      color: Theme.of(
        context,
      ).colorScheme.surfaceContainerHighest.withValues(alpha: .45),
      border: Border(
        left: BorderSide(
          color: Theme.of(context).colorScheme.primary,
          width: 3,
        ),
      ),
    ),
    code: TextStyle(
      fontFamily: kIsWeb ? 'RoveMono' : 'monospace',
      fontFamilyFallback: const ['RoveCjk', 'RoveText'],
      fontSize: 13,
      backgroundColor: Theme.of(
        context,
      ).colorScheme.surfaceContainerHighest.withValues(alpha: .5),
    ),
    codeblockDecoration: const BoxDecoration(color: Colors.transparent),
    codeblockPadding: EdgeInsets.zero,
  ),
  builders: {'pre': CodeBuilder()},
  onTapLink: (text, href, title) {
    if (href == null) return;
    final target = localLink(href, path: path);
    if (target != null && taskId.isNotEmpty) {
      Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) =>
              FilePreview(controller: controller, taskId: taskId, path: target),
        ),
      );
      return;
    }
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('链接'),
        content: SelectableText(href),
        actions: [
          TextButton(
            onPressed: () => Clipboard.setData(ClipboardData(text: href)),
            child: const Text('复制链接'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  },
  imageBuilder: (uri, title, alt) => AuthImage(
    transport: controller.transport,
    taskId: taskId,
    source: localLink(uri.toString(), path: path) ?? imageSource(uri, path),
  ),
);

class AnswerPage extends StatelessWidget {
  const AnswerPage({
    super.key,
    required this.controller,
    required this.detail,
    this.machineName,
  });
  final String? machineName;
  final RoveController controller;
  final Json detail;
  bool get failed => detail['kind'] == 'failed';
  String get result => failed
      ? field(detail, 'error', '未记录失败原因，请在电脑端查看原生日志')
      : field(detail, 'answer');
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(
        [
          if (machineName != null) machineName,
          field(detail, 'result_title', '本轮结果'),
        ].join(' · '),
        overflow: TextOverflow.ellipsis,
      ),
      actions: [
        IconButton(
          tooltip: failed ? '复制错误' : '复制答复',
          icon: const Icon(Icons.copy_rounded),
          onPressed: () => Clipboard.setData(ClipboardData(text: result)),
        ),
      ],
    ),
    body: SafeArea(
      child: RovePageWidth(
        maxWidth: 880,
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            if (failed) ...[
              Text(
                '本轮失败',
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
              const SizedBox(height: 8),
              SelectableText(result),
            ] else
              markdownContent(
                context,
                controller,
                field(detail, 'task_id'),
                result,
              ),
            if (detail['truncated'] == true) const Text('仅显示前 256 KiB'),
          ],
        ),
      ),
    ),
    bottomNavigationBar: SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('进入会话'),
        ),
      ),
    ),
  );
}

Future<void> _showTools(BuildContext context, String title, Widget child) {
  FocusScope.of(context).unfocus();
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(ctx).textTheme.titleMedium,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                IconButton(
                  tooltip: '收起详情',
                  onPressed: () => Navigator.pop(ctx),
                  icon: const Icon(Icons.keyboard_arrow_down_rounded),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Flexible(child: child),
          ],
        ),
      ),
    ),
  );
}

class RichMessage extends StatefulWidget {
  const RichMessage({
    super.key,
    required this.controller,
    required this.item,
    this.onToggle,
    this.expanded = false,
    this.bodyOnly = false,
  });
  final VoidCallback? onToggle;
  final bool expanded, bodyOnly;
  final RoveController controller;
  final Json item;
  @override
  State<RichMessage> createState() => _RichMessageState();
}

class _RichMessageState extends State<RichMessage> {
  Widget? _rendered;
  (Brightness, String?, String)? _renderKey;
  Widget _toolBody(Json item) {
    final changes = objects(item['changes']);
    final text = field(item, 'text');
    final kind = field(item, 'kind');
    final content = objects(item['content']);
    final inline = widget.bodyOnly;
    if (kind == 'progress' || kind == 'subagent' || kind == 'notice') {
      return Padding(
        padding: const EdgeInsets.fromLTRB(32, 0, 12, 8),
        child: SelectableText(
          text,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      );
    }
    Widget change(Json part) {
      final action = switch (part['kind']) {
        'add' => '新增',
        'delete' => '删除',
        _ => '修改',
      };
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SelectableText(
              '$action · ${part['path']}${part['move_path'] == null ? '' : ' → ${part['move_path']}'}',
              minLines: 1,
              maxLines: 3,
            ),
          ),
          Flexible(
            child: DiffBlock(
              field(part, 'diff'),
              path: field(part, 'path'),
              kind: field(part, 'kind'),
              fullPage: changes.length == 1,
            ),
          ),
        ],
      );
    }

    if (changes.length == 1) return change(changes.single);
    if (changes.isNotEmpty)
      return ListView.separated(
        primary: false,
        physics: inline ? const NeverScrollableScrollPhysics() : null,
        shrinkWrap: true,
        itemCount: changes.length,
        itemBuilder: (_, i) => change(changes[i]),
        separatorBuilder: (_, _) => const SizedBox(height: 18),
      );
    return ListView(
      primary: false,
      physics: inline ? const NeverScrollableScrollPhysics() : null,
      shrinkWrap: true,
      children: [
        if (item['command'] != null)
          CodeBlock(field(item, 'command'), language: 'bash'),
        if (kind == 'file' || looksLikeDiff(text))
          DiffBlock(text, fullPage: true)
        else if (content.isNotEmpty)
          _parts(content)
        else if (text.isNotEmpty)
          SelectableText(
            text,
            style: const TextStyle(
              fontFamily: kIsWeb ? 'RoveMono' : 'monospace',
              fontFamilyFallback: ['RoveCjk', 'RoveText'],
              fontSize: 13,
            ),
          ),
      ],
    );
  }

  Future<void> _details(String title) async {
    final c = widget.controller;
    final id = field(widget.item, 'id');
    final notifier = c.items[id];
    await _showTools(
      context,
      title,
      notifier == null
          ? _toolBody(widget.item)
          : ValueListenableBuilder<Json>(
              valueListenable: notifier,
              builder: (ctx, item, _) => _toolBody(item),
            ),
    );
  }

  Widget _parts(List<Json> content, {bool user = false}) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final part in content)
        if (part['type'] == 'image')
          AuthImage(
            transport: widget.controller.transport,
            taskId: widget.controller.selected!,
            source: field(part, 'source'),
          )
        else if (user)
          QuestionReply.fromText(
                field(part, 'text'),
                onToggle: widget.onToggle,
              ) ??
              SelectableText(field(part, 'text'))
        else
          SelectableText(field(part, 'text')),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final item = widget.item,
        kind = field(item, 'kind'),
        text = field(item, 'text'),
        tool = isTool(item),
        complete = item['status'] == 'completed';
    if (widget.bodyOnly) return _toolBody(item);
    final content = tool ? const <Json>[] : objects(item['content']);
    final reply =
        kind == 'user' &&
            content.length <= 1 &&
            content.firstOrNull?['type'] != 'image'
        ? QuestionReply.fromText(
            content.isEmpty ? text : field(content.single, 'text'),
            onToggle: widget.onToggle,
          )
        : null;
    final firstChange = (item['changes'] as List?)?.firstOrNull;
    Widget body;
    if (tool) {
      body = const SizedBox.shrink();
    } else if (reply != null) {
      body = reply;
    } else if (content.isNotEmpty && !['assistant', 'plan'].contains(kind)) {
      body = _parts(content, user: kind == 'user' && content.length > 1);
    } else if (complete && ['assistant', 'plan'].contains(kind)) {
      final key = (
        Theme.of(context).brightness,
        widget.controller.selected,
        text,
      );
      if (_renderKey != key) {
        _renderKey = key;
        _rendered = markdownContent(
          context,
          widget.controller,
          widget.controller.selected!,
          text,
        );
      }
      body = _rendered!;
    } else {
      body = SelectableText(text.isEmpty ? '等待输出…' : text);
    }
    if (tool) {
      final failed = toolFailed(item);
      final icon = switch (kind) {
        'command' => Icons.terminal_rounded,
        'file' => Icons.difference_outlined,
        'progress' => Icons.notes_rounded,
        'notice' => Icons.info_outline_rounded,
        'subagent' => Icons.account_tree_outlined,
        _ => Icons.build_outlined,
      };
      final status = failed
          ? '失败 ${item['exit_code'] ?? ''}'
          : complete
          ? '完成'
          : const ['inProgress', 'running'].contains(item['status'])
          ? '执行中'
          : field(item, 'status');
      final label = switch (kind) {
        'command' => '命令输出',
        'file' => '文件修改',
        'progress' => '进度说明',
        'subagent' => '子 Agent 动态',
        'notice' => '会话事件',
        _ => '工具调用',
      };
      final summary = switch (kind) {
        'command' => commandSummary(item),
        'progress' || 'notice' || 'subagent' => text,
        _ => label,
      };
      return Semantics(
        button: true,
        expanded: widget.expanded,
        hint: widget.expanded ? '收起详情' : '展开详情',
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: widget.onToggle ?? () => _details('$label · $status'),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 46),
            child: Row(
              children: [
                const SizedBox(width: 6),
                Icon(
                  icon,
                  size: 17,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    summary.isEmpty ? label : summary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontFamily: kind == 'command' ? 'RoveMono' : null,
                    ),
                  ),
                ),
                if (kind == 'file' && firstChange is Map)
                  Flexible(
                    child: Text(
                      (firstChange['path']?.toString() ?? '').split('/').last,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                const SizedBox(width: 8),
                if (!complete || failed)
                  Text(
                    status,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: failed
                          ? Theme.of(context).colorScheme.error
                          : null,
                    ),
                  ),
                if (widget.expanded)
                  Tooltip(
                    message: '收起详情',
                    child: Icon(
                      Icons.keyboard_arrow_up_rounded,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  )
                else
                  const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
              ],
            ),
          ),
        ),
      );
    }
    return Align(
      alignment: kind == 'user' ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(maxWidth: kind == 'user' ? 680 : 900),
        padding: reply == null
            ? EdgeInsets.all(kind == 'user' ? 18 : 8)
            : const EdgeInsets.fromLTRB(16, 2, 16, 14),
        decoration: BoxDecoration(
          color: kind == 'user'
              ? Theme.of(context).colorScheme.primaryContainer
              : Colors.transparent,
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(20),
            topRight: const Radius.circular(20),
            bottomLeft: const Radius.circular(20),
            bottomRight: Radius.circular(kind == 'user' ? 6 : 20),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (reply == null)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (kind != 'user') ...[
                    const RoveMark(size: 24),
                    const SizedBox(width: 8),
                  ],
                  Text(
                    kind == 'user'
                        ? '你'
                        : kind == 'plan'
                        ? '执行计划'
                        : kind == 'image'
                        ? '图片'
                        : 'Codex',
                    style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            if (reply == null) const SizedBox(height: 12),
            body,
            if (item['truncated'] == true) const Text('已裁剪较早输出，完整原始记录保留在电脑上。'),
          ],
        ),
      ),
    );
  }
}
