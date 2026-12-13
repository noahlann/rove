import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import '../../core/controller.dart';
import 'rich_content.dart';
import 'transcript_scroll.dart';

/// Ordinary messages stay in lazy lists. Only open tool sections need their
/// own sliver so the header stops pinning when the section leaves the viewport.
class Transcript extends StatefulWidget {
  const Transcript({
    super.key,
    required this.controller,
    this.scroll,
    this.earlier,
    this.history,
    this.onExpand,
  });
  final RoveController controller;
  final ScrollController? scroll;
  final Widget? earlier;
  final List<Json>? history;
  final VoidCallback? onExpand;

  @override
  State<Transcript> createState() => _TranscriptState();
}

class _TranscriptState extends State<Transcript> {
  final _headers = <(bool, String), GlobalKey>{};
  final _historyScroll = ScrollController();
  ScrollController get _scroll => widget.scroll ?? _historyScroll;
  RoveController get c => widget.controller;

  @override
  void dispose() {
    _historyScroll.dispose();
    super.dispose();
  }

  void _toggle((bool, String) key, List<String> ids) {
    widget.onExpand?.call();
    final header = _headers[key];
    if (header != null) {
      // Keep the original row in place when its body shrinks above the viewport.
      final render = header.currentContext?.findRenderObject();
      if (render is RenderSliver &&
          render.constraints.scrollOffset + render.constraints.overlap > 0 &&
          _scroll.hasClients) {
        final p = _scroll.position;
        _scroll.jumpTo(
          (p.pixels -
                  render.constraints.scrollOffset -
                  render.constraints.overlap)
              .clamp(p.minScrollExtent, p.maxScrollExtent),
        );
      }
      setState(() {
        _headers.remove(key);
        if (key.$1) {
          for (final id in ids) {
            _headers.remove((false, id));
          }
        }
      });
      return;
    }
    setState(() => _headers[key] = GlobalKey());
  }

  Widget _row(
    List<String> ids,
    Map<String, Json>? history, {
    bool body = false,
  }) {
    final key = (ids.length > 1, ids.first);
    final open = _headers.containsKey(key);
    final toggle = c.toolSheets ? null : () => _toggle(key, ids);
    if (ids.length > 1)
      return MessageRow(c, ids, onToggle: toggle, expanded: open);
    Widget message(Json item) => RichMessage(
      controller: c,
      item: item,
      expanded: open,
      onToggle: isTool(item) ? toggle : widget.onExpand,
      bodyOnly: body,
    );
    if (history != null) return message(history[ids.first]!);
    return ValueListenableBuilder<Json>(
      valueListenable: c.items[ids.first]!,
      builder: (ctx, item, _) => message(item),
    );
  }

  List<Widget> _sections(List<List<String>> rows, Map<String, Json>? history) {
    final parts = <Widget>[];
    void ordinary(int start, int end) {
      if (end <= start) return;
      final indices = {
        for (int i = start; i < end; i++) rows[i].first: i - start,
      };
      parts.add(
        SliverList.builder(
          findChildIndexCallback: (key) =>
              key is ValueKey<String> ? indices[key.value] : null,
          itemCount: end - start,
          itemBuilder: (ctx, i) {
            final ids = rows[start + i];
            final item = history?[ids.first] ?? c.items[ids.first]!.value;
            final scroll = _scroll;
            final child = _row(ids, history);
            return Padding(
              key: ValueKey(ids.first),
              padding: EdgeInsets.only(bottom: isTool(item) ? 4 : 14),
              child: scroll is TranscriptScroll
                  ? TranscriptAnchor(
                      scroll: scroll,
                      id: ids.first,
                      child: child,
                    )
                  : child,
            );
          },
        ),
      );
    }

    int start = 0;
    for (int i = 0; i < rows.length; i++) {
      final ids = rows[i];
      final grouped = ids.length > 1;
      final key = (grouped, ids.first);
      final anchor = _headers[key];
      if (anchor == null) continue;
      ordinary(start, i);
      parts.add(
        SliverMainAxisGroup(
          key: ValueKey(key),
          slivers: [
            PinnedHeaderSliver(
              key: anchor,
              child: Material(
                color: Theme.of(context).scaffoldBackgroundColor,
                child: _row(ids, history),
              ),
            ),
            if (grouped)
              ..._sections([
                for (final id in ids) [id],
              ], history)
            else
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _row(ids, history, body: true),
                ),
              ),
          ],
        ),
      );
      start = i + 1;
    }
    ordinary(start, rows.length);
    return parts;
  }

  @override
  Widget build(BuildContext context) {
    final history = widget.history == null
        ? null
        : {for (final item in widget.history!) field(item, 'id'): item};
    final rows = history == null
        ? messageRows(
            c,
            keepSingle: (id) =>
                _headers.containsKey((false, id)) &&
                !_headers.containsKey((true, id)),
          )
        : [
            for (final id in history.keys) [id],
          ];
    _headers.removeWhere(
      (key, _) =>
          c.toolSheets ||
          !(history?.containsKey(key.$2) ?? c.items.containsKey(key.$2)),
    );
    return CustomScrollView(
      controller: _scroll,
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: 16)),
        if (widget.earlier != null) SliverToBoxAdapter(child: widget.earlier),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverMainAxisGroup(slivers: _sections(rows, history)),
        ),
        const SliverToBoxAdapter(child: SizedBox(height: 18)),
      ],
    );
  }
}
