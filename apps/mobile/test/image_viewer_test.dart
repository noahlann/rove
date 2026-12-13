import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:rove/core/transport.dart';
import 'package:rove/features/live/rich_content.dart';

class _ImageSource extends RoveTransport {
  _ImageSource() : super('http://127.0.0.1:4786', 'test-viewer-12345678');
  final bytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAKAAAABQCAMAAACpg44GAAAAA1BMVEUKWffiTTmuAAAAIklEQVRo3u3BAQEAAACCIP+vbkhAAQAAAAAAAAAAAAAA8GQyUAABjmxFVQAAAABJRU5ErkJggg==',
  );
  int downloads = 0;
  @override
  Future<Uint8List> raw(
    String path, {
    Map<String, dynamic>? body,
    String method = 'GET',
    Uint8List? bytes,
    int limit = 10 * 1024 * 1024,
  }) async {
    downloads++;
    return this.bytes;
  }
}

Future<_ImageSource> open(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  final source = _ImageSource();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Center(
          child: AuthImage(
            transport: source,
            taskId: 'fixture',
            source: 'shot.png',
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.runAsync(() async {
    for (final size in [1200, 2400]) {
      await precacheImage(
        ResizeImage(
          MemoryImage(source.bytes),
          width: size,
          height: size,
          policy: ResizeImagePolicy.fit,
        ),
        tester.element(find.byType(AuthImage)),
      );
    }
  });
  await tester.pumpAndSettle();
  await tester.tap(find.byType(AuthImage));
  await tester.pumpAndSettle();
  expect(find.byType(Dialog), findsNothing);
  expect(tester.getSize(find.byType(InteractiveViewer)), const Size(390, 844));
  return source;
}

TransformationController transform(WidgetTester tester) => tester
    .widget<InteractiveViewer>(find.byType(InteractiveViewer))
    .transformationController!;

Future<void> doubleTap(WidgetTester tester, Offset point) async {
  await tester.tapAt(point);
  await tester.pump(const Duration(milliseconds: 70));
  await tester.tapAt(point);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'double tap zooms at the finger; controls reset; no re-download',
    (tester) async {
      final source = await open(tester);
      final t = transform(tester);
      const focus = Offset(280, 422);
      await doubleTap(tester, focus);
      expect(t.value.getMaxScaleOnAxis(), 3);
      expect(t.toScene(focus).dx, closeTo(focus.dx, .1));
      expect(find.text('300%'), findsOneWidget);
      await tester.dragFrom(const Offset(200, 390), const Offset(110, 160));
      await tester.pumpAndSettle();
      expect(t.toScene(focus).dx, lessThan(focus.dx));
      expect(t.toScene(focus).dy, closeTo(focus.dy, .1));
      await tester.tap(find.byTooltip('适应屏幕'));
      await tester.pumpAndSettle();
      expect(t.value.isIdentity(), isTrue);
      await tester.tap(find.byTooltip('放大'));
      await tester.pumpAndSettle();
      expect(find.text('150%'), findsOneWidget);
      await tester.tap(find.byTooltip('缩小'));
      await tester.pumpAndSettle();
      expect(t.value.isIdentity(), isTrue);
      await tester.tap(find.byTooltip('关闭图片'));
      await tester.pumpAndSettle();
      expect(find.byType(AuthImage), findsOneWidget);
      expect(source.downloads, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('two-finger zoom, toggle overlays and pull down only at fit', (
    tester,
  ) async {
    await open(tester);
    final t = transform(tester);
    final one = await tester.startGesture(const Offset(150, 410), pointer: 1);
    final two = await tester.startGesture(const Offset(240, 410), pointer: 2);
    await tester.pump();
    for (int i = 1; i < 6; i++) {
      await one.moveTo(Offset(150 - i * 20, 410));
      await two.moveTo(Offset(240 + i * 20, 410));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await one.up();
    await two.up();
    await tester.pumpAndSettle();
    expect(t.value.getMaxScaleOnAxis(), greaterThan(1.5));
    await tester.drag(find.byType(InteractiveViewer), const Offset(0, 210));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    await doubleTap(tester, const Offset(200, 400));
    expect(t.value.isIdentity(), isTrue);
    await tester.tapAt(const Offset(180, 401));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.byTooltip('关闭图片'), findsNothing);
    await tester.drag(find.byType(InteractiveViewer), const Offset(0, 210));
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('rotation preserves focus and system back releases orientation', (
    tester,
  ) async {
    final modes = <List<dynamic>>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations')
        modes.add(call.arguments as List<dynamic>);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await open(tester);
    await doubleTap(tester, const Offset(260, 420));
    final t = transform(tester);
    final fraction = t.toScene(const Offset(195, 422)).dx / 390;
    await tester.tap(find.byTooltip('切换横屏'));
    await tester.pump();
    expect(modes.last, [
      'DeviceOrientation.landscapeLeft',
      'DeviceOrientation.landscapeRight',
    ]);
    tester.view.physicalSize = const Size(844, 390);
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(InteractiveViewer)),
      const Size(844, 390),
    );
    expect(t.value.getMaxScaleOnAxis(), 3);
    expect(t.toScene(const Offset(422, 195)).dx / 844, closeTo(fraction, .015));
    expect(find.byTooltip('切换竖屏'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(modes.last, isEmpty);
    expect(find.byType(AuthImage), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('fixed-size window can still switch to a landscape canvas', (
    tester,
  ) async {
    await open(tester);
    await tester.tap(find.byTooltip('切换横屏'));
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(InteractiveViewer)),
      const Size(844, 390),
    );
    await tester.tap(find.byTooltip('切换竖屏'));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byType(InteractiveViewer)),
      const Size(390, 844),
    );
    await tester.tap(find.byTooltip('关闭图片'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
