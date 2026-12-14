import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Follow only the main transcript. Nested code panes have independent positions.
class TranscriptScroll extends ScrollController {
  TranscriptScroll() : super(keepScrollOffset: false);

  bool following = true;
  final _rows = <_RowMarker>{};
  bool get touching => hasClients && (position as _Position).touching;

  void reading() {
    following = false;
    if (hasClients) (position as _Position).forgetAnchors();
  }

  void holdRow(String id) {
    following = false;
    if (hasClients) (position as _Position).holdRow(id);
  }

  void holdHistoryPage(GlobalKey page) {
    if (!hasClients || following || position.pixels >= 0) return;
    final sliver = page.currentContext?.findRenderObject();
    if (sliver is RenderSliver && sliver.geometry != null) {
      (position as _Position)._historyPage = (
        sliver,
        sliver.constraints.precedingScrollExtent,
      );
    }
  }

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _Position(
    this,
    physics: physics,
    context: context,
    oldPosition: oldPosition,
  );
}

class _Position extends ScrollPositionWithSingleContext {
  _Position(
    this.owner, {
    required super.physics,
    required super.context,
    super.oldPosition,
  }) : super(keepScrollOffset: false);
  final TranscriptScroll owner;
  final _visible = <String, double>{};
  (RenderSliver, double)? _historyPage;
  int _passes = 0;
  bool _skip = false;
  double _dragPoint = 0;
  bool get touching =>
      activity is DragScrollActivity || activity is HoldScrollActivity;

  @override
  Drag drag(DragStartDetails details, VoidCallback dragCancelCallback) {
    _dragPoint = pixels + details.localPosition.dy;
    return super.drag(details, dragCancelCallback);
  }

  void forgetAnchors() {
    _visible.clear();
    _skip = true;
  }

  void holdRow(String id) {
    _visible.removeWhere((key, _) => key != id);
    _skip = false;
  }

  // While dragging, keep the row under the finger. At rest, prefer the first
  // row starting in view, or the row spanning the viewport.
  double _anchorDelta() {
    final dragging = activity is DragScrollActivity;
    final point = dragging ? _dragPoint : _lastPixels;
    double? first, previous, firstDelta, previousDelta;
    for (final row in owner._rows) {
      final before = _visible[row.id];
      if (before == null) continue;
      final after = row.offset;
      if (after == null) continue;
      if (dragging ? before > point : before >= point) {
        if (first == null || before < first) {
          first = before;
          firstDelta = after - before;
        }
      } else if (previous == null || before > previous) {
        previous = before;
        previousDelta = after - before;
      }
    }
    return dragging
        ? previousDelta ?? firstDelta ?? 0
        : firstDelta ?? previousDelta ?? 0;
  }

  double _lastPixels = 0;
  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    final idle = activity is IdleScrollActivity;
    final pin = owner.following && idle;
    final preserve =
        (idle || touching) && !_skip && !pin && _visible.isNotEmpty;
    // Correct only the layout delta; keep drag distance and overscroll intact.
    final page = _historyPage;
    _historyPage = null;
    final delta = page != null && page.$1.attached
        ? page.$2 - page.$1.constraints.precedingScrollExtent
        : preserve
        ? _anchorDelta()
        : 0.0;
    final target = pin
        ? maxScrollExtent
        : touching
        ? pixels + delta
        : idle
        ? (pixels + delta).clamp(minScrollExtent, maxScrollExtent)
        : pixels;
    // SliverList estimates the tail until its last child has been laid out.
    // Retry inside layout, never schedule jumpTo after the frame was painted.
    if (target.isFinite && (target - pixels).abs() > .25 && _passes < 6) {
      _passes++;
      _visible.clear();
      if (activity is DragScrollActivity) _dragPoint += delta;
      correctPixels(target);
      return false;
    }
    _passes = 0;
    _skip = false;
    if (!super.applyContentDimensions(minScrollExtent, maxScrollExtent))
      return false;
    _visible.clear();
    _lastPixels = pixels;
    if (!pin) {
      for (final row in owner._rows) {
        final top = row.offset;
        if (top != null && top < pixels + viewportDimension)
          _visible[row.id] = top;
      }
    }
    return true;
  }
}

/// Registered only while the corresponding lazy child is mounted.
class TranscriptAnchor extends SingleChildRenderObjectWidget {
  const TranscriptAnchor({
    super.key,
    required this.scroll,
    required this.id,
    required super.child,
  });
  final TranscriptScroll scroll;
  final String id;

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
      _RowMarker(scroll, id);
  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RowMarker renderObject,
  ) {
    renderObject.update(scroll, id);
  }
}

class _RowMarker extends RenderProxyBox {
  _RowMarker(this.scroll, this.id);
  TranscriptScroll scroll;
  String id;
  double _height = 0;

  @override
  void performLayout() {
    super.performLayout();
    _height = size.height;
  }

  double? get offset {
    RenderObject row = this;
    while (row.parent is RenderBox) {
      row = row.parent!;
    }
    final sliver = row.parent;
    final data = row.parentData;
    if (sliver is! RenderSliverList ||
        data is! SliverMultiBoxAdaptorParentData ||
        data.layoutOffset == null ||
        data.keptAlive)
      return null;
    final offset =
        sliver.constraints.precedingScrollExtent + data.layoutOffset!;
    // Older messages grow upwards before the live sliver. Their offsets
    // measure the distance to the bottom of a row, not its top.
    final viewport = RenderAbstractViewport.maybeOf(sliver);
    final origin = viewport is RenderViewport
        ? viewport.anchor * sliver.constraints.viewportMainAxisExtent
        : 0.0;
    return sliver.constraints.growthDirection == GrowthDirection.reverse
        ? origin - offset - _height
        : origin + offset;
  }

  void update(TranscriptScroll next, String name) {
    if (scroll != next) {
      scroll._rows.remove(this);
      scroll = next;
      if (attached) scroll._rows.add(this);
    }
    id = name;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    scroll._rows.add(this);
  }

  @override
  void detach() {
    scroll._rows.remove(this);
    super.detach();
  }
}
