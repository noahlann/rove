import 'package:flutter/material.dart';
import 'package:highlight/highlight.dart' as syntax;
import 'package:flutter/services.dart';
import 'package:flutter_highlight/themes/github.dart';
import 'package:flutter_highlight/themes/atom-one-dark.dart';

// The built-in INI grammar rejects the whole TOML document on inline tables.
final _configLanguage = () {
  syntax.highlight.registerLanguage(
    'rove-config',
    syntax.Mode(
      contains: [
        syntax.Mode(className: 'comment', begin: '#', end: r'$'),
        syntax.Mode(className: 'section', begin: r'^\s*\[', end: r'\]+'),
        syntax.Mode(className: 'attribute', begin: r'[\w.-]+(?=\s*=)'),
        syntax.Mode(className: 'string', begin: '"', end: '"'),
        syntax.Mode(className: 'string', begin: "'", end: "'"),
        syntax.Mode(className: 'literal', begin: r'\b(true|false|\d+)\b'),
      ],
    ),
  );
  return 'rove-config';
}();

String codeLanguage(String value) {
  final tag = value.trim().toLowerCase().split(RegExp(r'\s+')).first;
  const aliases = {
    'sh': 'bash',
    'zsh': 'bash',
    'shell': 'bash',
    'ps1': 'powershell',
    'toml': 'ini',
    'py': 'python',
    'rs': 'rust',
    'js': 'javascript',
    'jsx': 'javascript',
    'mjs': 'javascript',
    'ts': 'typescript',
    'ets': 'typescript',
    'arkts': 'typescript',
    'cc': 'cpp',
    'hpp': 'cpp',
    'cxx': 'cpp',
    'csharp': 'cs',
    'go.mod': 'go',
    'zshrc': 'bash',
    'jsonc': 'json',
    'udiff': 'diff',
    'git-diff': 'diff',
    'tsx': 'typescript',
    'html': 'xml',
    'svg': 'xml',
    'md': 'markdown',
    'yml': 'yaml',
    'json5': 'json',
    'kt': 'kotlin',
    'c': 'cpp',
    'h': 'cpp',
    'rb': 'ruby',
    'cs': 'cs',
    'c#': 'cs',
    'c++': 'cpp',
    'patch': 'diff',
  };
  const supported = {
    'bash',
    'python',
    'rust',
    'dart',
    'javascript',
    'typescript',
    'json',
    'yaml',
    'ini',
    'sql',
    'css',
    'xml',
    'java',
    'kotlin',
    'cpp',
    'go',
    'markdown',
    'vue',
    'less',
    'scss',
    'php',
    'powershell',
    'swift',
    'diff',
    'ruby',
    'dockerfile',
    'lua',
    'makefile',
    'cs',
    'graphql',
  };
  return aliases[tag] ?? (supported.contains(tag) ? tag : 'plaintext');
}

final _hunk = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
final _patch = RegExp(
  r'^(?:diff --git |@@ -\d+|--- .+\n\+\+\+ |\*\*\* (?:Begin Patch|Update File:|Add File:|Delete File:))',
  multiLine: true,
);
final _ansi = RegExp(r'\x1b\[[0-9;?]*[a-zA-Z]');
bool looksLikeDiff(String text) {
  final sample = text.length > 4096 ? text.substring(0, 4096) : text;
  return _patch.hasMatch(sample.replaceAll(_ansi, ''));
}

class CodeBlock extends StatelessWidget {
  const CodeBlock(
    this.text, {
    super.key,
    this.language = '',
    this.fullPage = false,
  });
  final String text, language;
  final bool fullPage;
  @override
  Widget build(BuildContext context) =>
      _SourceView(text, language: language, diff: false, fullPage: fullPage);
}

class DiffBlock extends StatelessWidget {
  const DiffBlock(
    this.text, {
    super.key,
    this.path = '',
    this.kind = 'update',
    this.fullPage = false,
  });
  final String text, path, kind;
  final bool fullPage;
  @override
  Widget build(BuildContext context) => _SourceView(
    text,
    language: path.split('.').last,
    diff: true,
    kind: kind,
    fullPage: fullPage,
  );
}

enum _Mark { normal, addition, deletion, header }

typedef _Line = ({
  String value,
  String language,
  _Mark mark,
  int? before,
  int? after,
});

class _SourceView extends StatefulWidget {
  const _SourceView(
    this.text, {
    required this.language,
    required this.diff,
    required this.fullPage,
    this.kind = 'update',
  });
  final String text, language, kind;
  final bool diff, fullPage;
  @override
  State<_SourceView> createState() => _SourceViewState();
}

class _SourceViewState extends State<_SourceView> {
  final _lines = <_Line>[];
  final _cache = <int, TextSpan>{};
  int _columns = 0, _added = 0, _deleted = 0;
  late bool _dark;
  late Map<String, TextStyle> _theme;
  @override
  void initState() {
    super.initState();
    _index();
  }

  @override
  void didUpdateWidget(_SourceView old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text ||
        old.language != widget.language ||
        old.diff != widget.diff ||
        old.kind != widget.kind)
      _index();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dark = Theme.of(context).brightness == Brightness.dark;
    _theme = _dark
        ? atomOneDarkTheme
        : {
            ...githubTheme,
            'keyword': const TextStyle(
              color: Color(0xff984432),
              fontWeight: FontWeight.w600,
            ),
            'attr': const TextStyle(color: Color(0xff10539e)),
            'attribute': const TextStyle(color: Color(0xff10539e)),
            'string': const TextStyle(color: Color(0xff157152)),
          };
    _cache.clear();
  }

  void _index() {
    _lines.clear();
    _cache.clear();
    _columns = _added = _deleted = 0;
    final raw = widget.text
        .replaceAll(_ansi, '')
        .replaceAll('\r\n', '\n')
        .split('\n');
    if (raw.length > 1 && raw.last.isEmpty) raw.removeLast();
    var lang = codeLanguage(widget.language);
    final bare =
        widget.diff &&
        (widget.kind == 'add' || widget.kind == 'delete') &&
        !looksLikeDiff(widget.text) &&
        !raw.every(
          (line) =>
              line.isEmpty || line.startsWith(widget.kind == 'add' ? '+' : '-'),
        );
    int? old, next;
    bool inHunk = false;
    for (var i = 0; i < raw.length; i++) {
      var value = raw[i].replaceAll('\t', '    ');
      var mark = _Mark.normal;
      int? before, after;
      if (!widget.diff) {
        after = i + 1;
      } else {
        if (bare) value = (widget.kind == 'add' ? '+' : '-') + value;
        final match = _hunk.firstMatch(value);
        if (match != null) {
          old = int.tryParse(match[1]!);
          next = int.tryParse(match[2]!);
          inHunk = true;
          mark = _Mark.header;
        } else if (value.startsWith('diff ') ||
            value.startsWith('index ') ||
            value.startsWith('*** ') ||
            value.startsWith('@@') ||
            value.startsWith('\\ No newline') ||
            (!inHunk &&
                (value.startsWith('+++ ') || value.startsWith('--- ')))) {
          mark = _Mark.header;
          if (value.startsWith('diff ') || value.startsWith('*** ')) {
            inHunk = false;
            old = next = null;
          }
          if (value.startsWith('+++ ') ||
              value.startsWith('--- ') ||
              value.startsWith('*** ')) {
            final ext = codeLanguage(value.split('\t').first.split('.').last);
            if (ext != 'plaintext') lang = ext;
          }
        } else {
          if (value.startsWith('+')) {
            mark = _Mark.addition;
            _added++;
          }
          if (value.startsWith('-')) {
            mark = _Mark.deletion;
            _deleted++;
          }
          if (mark != _Mark.addition && old != null) before = old++;
          if (mark != _Mark.deletion && next != null) after = next++;
          if (bare || (!inHunk && widget.kind != 'update')) {
            if (mark == _Mark.addition) after = _added;
            if (mark == _Mark.deletion) before = _deleted;
          }
        }
      }
      var cols = 0;
      for (final c in value.codeUnits) {
        cols += c < 128 ? 1 : 2;
      }
      if (cols > _columns) _columns = cols;
      _lines.add((
        value: value,
        language: lang,
        mark: mark,
        before: before,
        after: after,
      ));
    }
  }

  TextSpan _highlight(int index, _Line row, Color foreground) {
    final cached = _cache[index];
    if (cached != null) return cached;
    final v = row.value;
    final prefix =
        widget.diff &&
            row.mark != _Mark.header &&
            v.isNotEmpty &&
            '+- '.contains(v[0])
        ? v[0]
        : '';
    final source = v.substring(prefix.length);
    TextSpan span = TextSpan(text: v);
    if (row.mark != _Mark.header &&
        source.isNotEmpty &&
        source.length <= 1024 &&
        row.language != 'plaintext') {
      try {
        final nodes = syntax.highlight
            .parse(
              source,
              language: row.language == 'ini' ? _configLanguage : row.language,
            )
            .nodes;
        TextSpan convert(syntax.Node n) => TextSpan(
          text: n.value,
          style: _theme[n.className],
          children: n.children?.map(convert).toList(),
        );
        if (nodes != null) {
          final candidate = TextSpan(
            children: [
              if (prefix.isNotEmpty)
                TextSpan(
                  text: prefix,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: foreground,
                  ),
                ),
              ...nodes.map(convert),
            ],
          );
          if (candidate.toPlainText() == v) span = candidate;
        }
      } catch (_) {
        // A grammar failure must not hide the original line.
      }
    }
    if (_cache.length >= 96) _cache.remove(_cache.keys.first);
    _cache[index] = span;
    return span;
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final positive = _dark ? const Color(0xff77e0a6) : const Color(0xff09663e);
    final negative = _dark ? const Color(0xffff9a9a) : const Color(0xffa62632);
    final scaled = MediaQuery.textScalerOf(context).scale(13);
    final lineHeight = (scaled * 1.6).ceilToDouble() + 2;
    final visibleHeight = widget.fullPage
        ? MediaQuery.sizeOf(context).height * .70
        : 340.0;
    final height = (_lines.length * lineHeight).clamp(
      lineHeight,
      visibleHeight,
    );
    final mono = TextStyle(
      fontFamily: 'RoveMono',
      fontFamilyFallback: const ['RoveCjk', 'RoveText'],
      fontSize: 13,
      height: 1.45,
      color: colors.onSurface,
    );
    final gutter = widget.diff ? 11 : 6;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(12),
        color: colors.surfaceContainerLow,
        border: Border.all(color: colors.outlineVariant, width: .6),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    widget.diff
                        ? 'Diff'
                        : widget.language.isEmpty
                        ? '代码'
                        : widget.language,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                ),
                if (widget.diff) ...[
                  Text(
                    '+' + _added.toString(),
                    style: mono.copyWith(color: positive),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '-' + _deleted.toString(),
                    style: mono.copyWith(color: negative),
                  ),
                ],
                TextButton.icon(
                  label: const Text('复制'),
                  onPressed: () =>
                      Clipboard.setData(ClipboardData(text: widget.text)),
                  icon: const Icon(Icons.copy_rounded, size: 17),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Flexible(
            child: LayoutBuilder(
              builder: (ctx, box) {
                final width = (_columns * scaled * .68 + scaled * gutter + 24)
                    .clamp(box.minWidth, double.infinity);
                return SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  primary: false,
                  child: SizedBox(
                    height: height.clamp(0.0, box.maxHeight),
                    width: width,
                    child: ListView.builder(
                      primary: false,
                      padding: EdgeInsets.zero,
                      cacheExtent: lineHeight * 3,
                      itemExtent: lineHeight,
                      itemCount: _lines.length,
                      itemBuilder: (ctx, index) {
                        final row = _lines[index];
                        final color = switch (row.mark) {
                          _Mark.addition => positive,
                          _Mark.deletion => negative,
                          _Mark.header => colors.primary,
                          _Mark.normal => colors.onSurface,
                        };
                        final numbers = widget.diff
                            ? (row.before?.toString() ?? '').padLeft(5) +
                                  ' ' +
                                  (row.after?.toString() ?? '').padLeft(5)
                            : (row.after?.toString() ?? '').padLeft(5);
                        return ColoredBox(
                          color: row.mark == _Mark.normal
                              ? Colors.transparent
                              : color.withValues(alpha: _dark ? 0.16 : 0.095),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text.rich(
                              TextSpan(
                                children: [
                                  TextSpan(
                                    text: numbers + '  ',
                                    style: mono.copyWith(
                                      color: colors.onSurfaceVariant.withValues(
                                        alpha: .75,
                                      ),
                                    ),
                                  ),
                                  _highlight(index, row, color),
                                ],
                              ),
                              style: mono.copyWith(color: color),
                              softWrap: false,
                              maxLines: 1,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
