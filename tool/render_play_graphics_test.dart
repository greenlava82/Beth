// Draws the Google Play listing graphics into store/play/ from
// assets/branding. Run: flutter test tool/render_play_graphics_test.dart
// Play rejects a feature graphic with alpha, so then convert and remove it:
// sips -s format jpeg store/play/feature-graphic.png \
//   --out store/play/feature-graphic.jpg
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

Future<ui.Image> _load(String path) async {
  final codec = await ui.instantiateImageCodec(File(path).readAsBytesSync());
  return (await codec.getNextFrame()).image;
}

Future<void> _render(
  String out,
  int width,
  int height,
  String mark,
  ui.Rect target,
) async {
  final image = await _load(mark);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..color = const ui.Color(0xFF1E1846),
  );
  canvas.drawImageRect(
    image,
    ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
    target,
    ui.Paint()..filterQuality = ui.FilterQuality.high,
  );
  final result = await recorder.endRecording().toImage(width, height);
  final bytes = await result.toByteData(format: ui.ImageByteFormat.png);
  File(out)
    ..createSync(recursive: true)
    ..writeAsBytesSync(bytes!.buffer.asUint8List());
}

void main() {
  testWidgets('render Play graphics', (tester) async {
    await tester.runAsync(() async {
      await _render(
        'store/play/icon-512.png',
        512,
        512,
        'assets/branding/icon.png',
        const ui.Rect.fromLTWH(0, 0, 512, 512),
      );
      await _render(
        'store/play/feature-graphic.png',
        1024,
        500,
        'assets/branding/splash.png',
        const ui.Rect.fromLTWH(287, 25, 450, 450),
      );
    });
  });
}
