import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Open a new route, not a dialog constrained by the message or the sheet.
Future<void> openImageViewer(BuildContext context, Uint8List bytes) {
  FocusManager.instance.primaryFocus?.unfocus();
  return Navigator.of(context, rootNavigator: true).push<void>(
    PageRouteBuilder<void>(
      settings: const RouteSettings(name: 'image-viewer'),
      transitionDuration: const Duration(milliseconds: 160),
      reverseTransitionDuration: const Duration(milliseconds: 140),
      transitionsBuilder: (ctx, animation, _, child) =>
          MediaQuery.disableAnimationsOf(ctx)
          ? child
          : FadeTransition(opacity: animation, child: child),
      pageBuilder: (_, _, _) => _ImageViewer(bytes),
    ),
  );
}

class _ImageViewer extends StatefulWidget {
  const _ImageViewer(this.bytes);
  final Uint8List bytes;

  @override
  State<_ImageViewer> createState() => _ImageViewerState();
}

class _ImageViewerState extends State<_ImageViewer> {
  late final ImageStream _stream;
  late final ImageStreamListener _listener;
  ImageInfo? _frame;
  Object? _error;
  bool _controls = true;
  bool? _requestedLandscape;
  bool _fallback = false;
  Timer? _rotationTimer;

  @override
  void initState() {
    super.initState();
    _stream = ResizeImage(
      MemoryImage(widget.bytes),
      width: 2400,
      height: 2400,
      policy: ResizeImagePolicy.fit,
    ).resolve(ImageConfiguration.empty);
    _listener = ImageStreamListener(
      (frame, sync) {
        final old = _frame;
        setState(() => _frame = frame);
        old?.dispose();
      },
      onError: (Object error, StackTrace? stack) {
        if (mounted) setState(() => _error = error);
      },
    );
    _stream.addListener(_listener);
    _orient(DeviceOrientation.values);
  }

  Future<void> _orient(List<DeviceOrientation> orientations) async {
    if (kIsWeb) return;
    try {
      await SystemChrome.setPreferredOrientations(orientations);
    } on PlatformException catch (e) {
      debugPrint('Image viewer orientation: $e');
    } on MissingPluginException {
      // The in-app quarter turn works without platform rotation.
    }
  }

  void _rotate(bool toLandscape) {
    _rotationTimer?.cancel();
    setState(() {
      _requestedLandscape = toLandscape;
      _fallback = kIsWeb;
    });
    if (!kIsWeb) {
      _orient(
        toLandscape
            ? const [
                DeviceOrientation.landscapeLeft,
                DeviceOrientation.landscapeRight,
              ]
            : const [DeviceOrientation.portraitUp],
      );
      // Multi-window and rotation-locked hosts may ignore the request.
      _rotationTimer = Timer(const Duration(milliseconds: 650), () {
        if (mounted) setState(() => _fallback = true);
      });
    }
  }

  @override
  void dispose() {
    _rotationTimer?.cancel();
    _stream.removeListener(_listener);
    _frame?.dispose();
    _orient(const []);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final landscape =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final rotateInside =
        _fallback &&
        _requestedLandscape != null &&
        landscape != _requestedLandscape;
    final horizontal = rotateInside ? !landscape : landscape;
    final frame = _frame;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: Stack(
          fit: StackFit.expand,
          children: [
            if (_error != null)
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    '图片无法解码：$_error',
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              )
            else if (frame == null)
              const Center(
                child: CircularProgressIndicator(color: Colors.white),
              )
            else
              RotatedBox(
                quarterTurns: rotateInside ? 1 : 0,
                child: LayoutBuilder(
                  builder: (ctx, box) => _ImageCanvas(
                    frame: frame,
                    viewport: box.biggest,
                    controls: _controls,
                    onToggle: () => setState(() => _controls = !_controls),
                  ),
                ),
              ),
            if (_controls || _error != null)
              SafeArea(
                minimum: const EdgeInsets.all(10),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _control(
                        Icons.close_rounded,
                        '关闭图片',
                        () => Navigator.pop(context),
                      ),
                      if (frame != null)
                        _control(
                          horizontal
                              ? Icons.stay_current_portrait_rounded
                              : Icons.stay_current_landscape_rounded,
                          horizontal ? '切换竖屏' : '切换横屏',
                          () => _rotate(!horizontal),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

Widget _control(IconData icon, String label, VoidCallback action) => Material(
  shape: const CircleBorder(),
  color: Colors.black54,
  child: IconButton(
    tooltip: label,
    color: Colors.white,
    onPressed: action,
    icon: Icon(icon),
  ),
);

const _maxZoom = 12.0;

// The gesture surface covers the screen. Clamp the actual fitted image, not
// the black margins around wide screenshots or tall documents.
class _ImageTransform extends TransformationController {
  _ImageTransform(this.viewport, this.fitted);
  Size viewport, fitted;

  double get zoom => value.getMaxScaleOnAxis();

  @override
  set value(Matrix4 next) {
    final scale = next.getMaxScaleOnAxis();
    final center = viewport.center(Offset.zero);
    final origin = center * (1 - scale);
    final dx = math.max(0.0, (fitted.width * scale - viewport.width) / 2);
    final dy = math.max(0.0, (fitted.height * scale - viewport.height) / 2);
    final translation = next.getTranslation();
    super.value = next.clone()
      ..setTranslationRaw(
        translation.x.clamp(origin.dx - dx, origin.dx + dx),
        translation.y.clamp(origin.dy - dy, origin.dy + dy),
        0,
      );
  }

  void zoomAt(double target, Offset focus) {
    final offset = focus - toScene(focus) * target;
    value = Matrix4.diagonal3Values(target, target, 1)
      ..setTranslationRaw(offset.dx, offset.dy, 0);
  }

  void resize(Size size, Size fit) {
    final oldCenter = viewport.center(Offset.zero);
    final relative = toScene(oldCenter) - oldCenter;
    final shifted = Offset(
      relative.dx * fit.width / fitted.width,
      relative.dy * fit.height / fitted.height,
    );
    final offset = size.center(Offset.zero) * (1 - zoom) - shifted * zoom;
    viewport = size;
    fitted = fit;
    value = value.clone()..setTranslationRaw(offset.dx, offset.dy, 0);
  }
}

class _ImageCanvas extends StatefulWidget {
  const _ImageCanvas({
    required this.frame,
    required this.viewport,
    required this.controls,
    required this.onToggle,
  });
  final ImageInfo frame;
  final Size viewport;
  final bool controls;
  final VoidCallback onToggle;

  @override
  State<_ImageCanvas> createState() => _ImageCanvasState();
}

class _ImageCanvasState extends State<_ImageCanvas> {
  Size get _fit => applyBoxFit(
    BoxFit.contain,
    Size(
      widget.frame.image.width.toDouble(),
      widget.frame.image.height.toDouble(),
    ),
    widget.viewport,
  ).destination;
  late final _transform = _ImageTransform(widget.viewport, _fit);
  Offset _focus = Offset.zero;
  Offset? _dragStart;
  bool _dismiss = false;

  @override
  void didUpdateWidget(_ImageCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewport != widget.viewport && !widget.viewport.isEmpty) {
      _transform.resize(widget.viewport, _fit);
    }
  }

  @override
  void dispose() {
    _transform.dispose();
    super.dispose();
  }

  void _zoom(double scale) => _transform.zoomAt(
    scale.clamp(1.0, _maxZoom),
    widget.viewport.center(Offset.zero),
  );

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onToggle,
        onDoubleTapDown: (details) => _focus = details.localPosition,
        onDoubleTap: () =>
            _transform.zoomAt(_transform.zoom > 1.01 ? 1 : 3, _focus),
        child: InteractiveViewer(
          transformationController: _transform,
          maxScale: _maxZoom,
          onInteractionStart: (d) {
            _dismiss = false;
            _dragStart = d.pointerCount == 1 && _transform.zoom <= 1.01
                ? d.localFocalPoint
                : null;
          },
          onInteractionUpdate: (d) {
            if (d.pointerCount != 1 || _transform.zoom > 1.01)
              _dragStart = null;
            final start = _dragStart;
            if (start == null) {
              _dismiss = false;
              return;
            }
            final delta = d.localFocalPoint - start;
            _dismiss = delta.dy > 85 && delta.dy > delta.dx.abs() * 1.5;
          },
          onInteractionEnd: (_) {
            if (_dismiss && ModalRoute.of(context)?.isCurrent == true)
              Navigator.pop(context);
            _dismiss = false;
          },
          child: RepaintBoundary(
            child: RawImage(
              image: widget.frame.image,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.medium,
            ),
          ),
        ),
      ),
      if (widget.controls)
        SafeArea(
          minimum: const EdgeInsets.only(bottom: 16),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Material(
              color: Colors.black.withValues(alpha: .72),
              borderRadius: BorderRadius.circular(28),
              child: ValueListenableBuilder<Matrix4>(
                valueListenable: _transform,
                builder: (ctx, _, _) => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: '缩小',
                      icon: const Icon(Icons.remove_rounded),
                      color: Colors.white,
                      disabledColor: Colors.white38,
                      onPressed: _transform.zoom > 1
                          ? () => _zoom(_transform.zoom / 1.5)
                          : null,
                    ),
                    Tooltip(
                      message: '适应屏幕',
                      child: TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.white,
                          minimumSize: const Size(68, 48),
                        ),
                        onPressed: () => _zoom(1),
                        child: Text('${(_transform.zoom * 100).round()}%'),
                      ),
                    ),
                    IconButton(
                      tooltip: '放大',
                      icon: const Icon(Icons.add_rounded),
                      color: Colors.white,
                      disabledColor: Colors.white38,
                      onPressed: _transform.zoom < _maxZoom
                          ? () => _zoom(_transform.zoom * 1.5)
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
    ],
  );
}
