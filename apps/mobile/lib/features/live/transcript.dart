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
    this.runtimeEpoch,
    this.historyCursor,
    this.onExpand,
  });
  final RoveController controller;
  final ScrollController? scroll;
  final Object? runtimeEpoch;
  final String? historyCursor;
  final VoidCallback? onExpand;

  @override
  State<Transcript> createState() => _TranscriptState();
}

class _TranscriptState extends State<Transcript> {
  final _headers = <(bool, String), GlobalKey>{};
  final _historyScroll = ScrollController();
  ScrollController get _scroll => widget.scroll ?? _historyScroll;
  RoveController get c => widget.controller;
  // The live sliver is the origin. History grows away from it in reverse
  // order, so prepending even a full page never shifts the visible rows.
  static const _origin = ValueKey('live-transcript');
  static const _headerHeight = 60.0;
  static const _windowPages = 8;
  static const _maxCursors = 512;
  final _cursors = <String>[];
  final _pages = <({GlobalKey key, List<Json> items})>[];
  int _firstPage = 0;
  int _requestVersion = 0;
  late String? _cursor = widget.historyCursor;
  String? _failure;
  bool? _loadingNewer;
  bool _retryNewer = false;

  @override
  void didUpdateWidget(Transcript oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.runtimeEpoch != widget.runtimeEpoch ||
        oldWidget.historyCursor != widget.historyCursor) {
      _requestVersion++;
      _loadingNewer = null;
      _failure = null;
    }
    if (oldWidget.historyCursor != widget.historyCursor) {
      _cursor = widget.historyCursor;
      _firstPage = 0;
      _cursors.clear();
      _pages.clear();
    }
  }

  Future<void> _loadEarlier({bool newer = false}) async {
    if (_loadingNewer != null || (newer && _firstPage == 0)) return;
    final index = newer ? _firstPage - 1 : _firstPage + _pages.length;
    final cursor = index < _cursors.length ? _cursors[index] : _cursor;
    final id = c.selected;
    if (id == null || cursor == null || index >= _maxCursors) return;
    final epoch = c.task?['runtime_epoch'],
        generation = c.task?['history_generation'];
    final version = ++_requestVersion;
    bool current() =>
        mounted &&
        version == _requestVersion &&
        !c.disposed &&
        c.selected == id &&
        c.task?['runtime_epoch'] == epoch &&
        c.task?['history_generation'] == generation &&
        c.task?['history_cursor'] == widget.historyCursor;
    setState(() {
      _loadingNewer = newer;
      _retryNewer = newer;
      _failure = null;
    });
    try {
      final page = await c.transport.request(
        Uri(
          pathSegments: ['', 'v1', 'tasks', id, 'history'],
          queryParameters: {'cursor': cursor},
        ).toString(),
      );
      if (!current()) return;
      final next = page['next_cursor'] as String?;
      if (next == cursor ||
          (index == _cursors.length && _cursors.contains(next)) ||
          (next?.length ?? 0) > 2048) {
        throw const FormatException('历史游标无效');
      }
      final items = objects(page['items']);
      if (page['items'] is! List || items.length > 24) {
        throw const FormatException('历史记录格式不正确');
      }
      if (index == _cursors.length) {
        _cursors.add(cursor);
        _cursor = next?.isEmpty == true ? null : next;
      }
      final scroll = _scroll;
      if (_pages.length == _windowPages && scroll is TranscriptScroll) {
        // The first retained page moves relative to the live origin.
        scroll.holdHistoryPage(_pages[newer ? 0 : 1].key);
      }
      final loaded = (key: GlobalKey(), items: items);
      if (newer) {
        _pages.insert(0, loaded);
        _firstPage--;
        if (_pages.length > _windowPages) _pages.removeLast();
      } else {
        _pages.add(loaded);
        if (_pages.length > _windowPages) {
          _pages.removeAt(0);
          _firstPage++;
        }
      }
    } catch (error) {
      if (current()) _failure = error.toString();
    } finally {
      if (current()) setState(() => _loadingNewer = null);
    }
  }

  Widget _historyHeader({bool newer = false}) {
    final theme = Theme.of(context);
    if (_loadingNewer == newer) {
      return const Center(
        child: SizedBox.square(
          dimension: 18,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            semanticsLabel: '加载历史记录',
          ),
        ),
      );
    }
    if (!newer &&
        _firstPage + _pages.length == _cursors.length &&
        (_cursor == null || _cursors.length == _maxCursors)) {
      return Center(
        child: Text(
          _cursor == null ? '已到最早记录' : '已达历史索引上限',
          style: theme.textTheme.bodySmall,
        ),
      );
    }
    final load = _loadingNewer != null
        ? null
        : () => _loadEarlier(newer: newer);
    if (_failure != null && _retryNewer == newer) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '加载失败：$_failure',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
            TextButton(onPressed: load, child: const Text('重试')),
          ],
        ),
      );
    }
    return Center(
      child: TextButton.icon(
        onPressed: load,
        icon: Icon(
          newer ? Icons.expand_more_rounded : Icons.expand_less_rounded,
          size: 18,
        ),
        label: Text(newer ? '加载较新的记录' : '更早的记录'),
      ),
    );
  }

  @override
  void dispose() {
    _historyScroll.dispose();
    super.dispose();
  }

  void _toggle((bool, String) key, List<String> ids, bool history) {
    final scroll = _scroll;
    if (history && scroll is TranscriptScroll) {
      scroll.holdRow(key.$2);
    } else {
      widget.onExpand?.call();
    }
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
    final toggle = c.toolSheets
        ? null
        : () => _toggle(key, ids, history != null);
    if (ids.length > 1)
      return MessageRow(
        c,
        history == null ? ids : ids.reversed.toList(),
        history: history,
        onToggle: toggle,
        expanded: open,
      );
    Widget message(Json item) => RichMessage(
      controller: c,
      item: item,
      expanded: open,
      onToggle: isTool(item) ? toggle : widget.onExpand,
      bodyOnly: body,
    );
    if (history != null) {
      final item = history[ids.first]!;
      if (open && isTool(item)) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            message(item),
            RichMessage(controller: c, item: item, bodyOnly: true),
          ],
        );
      }
      return message(item);
    }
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
            final child = Padding(
              key: scroll is TranscriptScroll ? null : ValueKey(ids.first),
              padding: EdgeInsets.only(bottom: isTool(item) ? 4 : 14),
              child: _row(ids, history),
            );
            return scroll is TranscriptScroll
                ? TranscriptAnchor(
                    key: ValueKey(ids.first),
                    scroll: scroll,
                    id: ids.first,
                    child: child,
                  )
                : child;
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
      if (history != null) {
        if (!grouped) continue;
        // The historical slivers grow upwards from the live origin.
        ordinary(start, i);
        parts.addAll(
          _sections([
            for (final id in ids) [id],
          ], history),
        );
        ordinary(i, i + 1);
        start = i + 1;
        continue;
      }
      ordinary(start, i);
      final header = Material(
        color: Theme.of(context).scaffoldBackgroundColor,
        child: _row(ids, history),
      );
      final details = grouped
          ? _sections([
              for (final id in ids) [id],
            ], history)
          : [
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _row(ids, history, body: true),
                ),
              ),
            ];
      parts.add(
        SliverMainAxisGroup(
          key: ValueKey(key),
          slivers: [
            PinnedHeaderSliver(key: anchor, child: header),
            ...details,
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
    bool keepSingle(String id) =>
        _headers.containsKey((false, id)) && !_headers.containsKey((true, id));
    final rows = messageRows(c, keepSingle: keepSingle);
    final history = <String, Json>{};
    final older = List.generate(_pages.length, (_) => <List<String>>[]);
    final pageOf = <String, int>{};
    for (int i = 0; i < _pages.length; i++) {
      for (final item in _pages[i].items.reversed) {
        final id = field(item, 'id');
        if (id.isEmpty || c.items.containsKey(id) || history.containsKey(id))
          continue;
        history[id] = item;
        pageOf[id] = i;
      }
    }
    for (final group in groupMessages(
      history.keys,
      (id) => history[id]!,
      keepSingle: keepSingle,
    )) {
      older[pageOf[group.first]!].add(group);
    }
    _headers.removeWhere(
      (key, _) =>
          c.toolSheets ||
          !(history.containsKey(key.$2) || c.items.containsKey(key.$2)),
    );
    final hasHistory = widget.historyCursor != null;
    final slivers = <Widget>[
      if (hasHistory)
        SliverToBoxAdapter(
          child: SizedBox(height: _headerHeight, child: _historyHeader()),
        ),
      for (int i = older.length - 1; i >= 0; i--)
        SliverPadding(
          key: _pages[i].key,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          sliver: SliverMainAxisGroup(slivers: _sections(older[i], history)),
        ),
      if (_firstPage > 0)
        SliverToBoxAdapter(
          child: SizedBox(
            height: _headerHeight,
            child: _historyHeader(newer: true),
          ),
        ),
      const SliverToBoxAdapter(key: _origin, child: SizedBox(height: 16)),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        sliver: SliverMainAxisGroup(slivers: _sections(rows, null)),
      ),
      const SliverToBoxAdapter(child: SizedBox(height: 18)),
    ];
    return LayoutBuilder(
      builder: (context, constraints) => CustomScrollView(
        controller: _scroll,
        center: _origin,
        anchor: hasHistory && constraints.maxHeight > 0
            ? (_headerHeight / constraints.maxHeight).clamp(0, 1)
            : 0,
        slivers: slivers,
      ),
    );
  }
}
