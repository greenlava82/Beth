// Draws the Google Play listing graphics into store/play/ from
// assets/branding and the Pixel captures in docs/screenshots.
// Run on a Mac (uses sips to write JPEGs, since Play wants no alpha):
// flutter test tool/render_play_graphics_test.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _background = ui.Color(0xFF1E1846);
const _lavender = ui.Color(0xFFCFBCFF);
const _white = ui.Color(0xFFFFFFFF);

// Capture in docs/screenshots, and its caption.
const _screenshots = [
  ('live-tempo', 'See the tempo\nyou\'re really playing'),
  ('drift-warning', 'Know when you\nrush or drag'),
  ('setlist', 'Every song\nat its own tempo'),
  ('edit-setlist', 'Edit your setlist\nin seconds'),
  ('build-a-show', 'Build a show\nas you play'),
  ('free-running', 'Or just follow\nthe tempo'),
  ('band-sync', 'Keep the band\ntogether'),
  ('menu', 'All your playlists\nin one place'),
];

Future<void> _loadFonts() async {
  final root = Platform.environment['FLUTTER_ROOT']!;
  final loader = FontLoader('Roboto');
  for (final weight in ['Regular', 'Bold']) {
    final bytes = File(
      '$root/bin/cache/artifacts/material_fonts/Roboto-$weight.ttf',
    ).readAsBytesSync();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}

Future<ui.Image> _load(String path) async {
  final codec = await ui.instantiateImageCodec(File(path).readAsBytesSync());
  return (await codec.getNextFrame()).image;
}

void _image(ui.Canvas canvas, ui.Image image, ui.Rect target) {
  canvas.drawImageRect(
    image,
    ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
    target,
    ui.Paint()..filterQuality = ui.FilterQuality.high,
  );
}

void _text(
  ui.Canvas canvas,
  String text,
  ui.Offset at,
  double width,
  double size, {
  ui.Color color = _white,
  ui.FontWeight weight = ui.FontWeight.bold,
  ui.TextAlign align = ui.TextAlign.left,
}) {
  final builder =
      ui.ParagraphBuilder(
          ui.ParagraphStyle(textAlign: align, fontFamily: 'Roboto'),
        )
        ..pushStyle(
          ui.TextStyle(
            color: color,
            fontSize: size,
            fontWeight: weight,
            fontFamily: 'Roboto',
            height: 1.2,
          ),
        )
        ..addText(text);
  final paragraph = builder.build()
    ..layout(ui.ParagraphConstraints(width: width));
  canvas.drawParagraph(paragraph, at);
}

Future<void> _render(
  String out,
  int width,
  int height,
  void Function(ui.Canvas canvas) draw,
) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  canvas.drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..color = _background,
  );
  draw(canvas);
  final image = await recorder.endRecording().toImage(width, height);
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  final jpeg = out.endsWith('.jpg');
  final png = File(jpeg ? '$out.png' : out)
    ..createSync(recursive: true)
    ..writeAsBytesSync(bytes!.buffer.asUint8List());
  if (!jpeg) return;
  final result = await Process.run('sips', [
    ...['-s', 'format', 'jpeg', '-s', 'formatOptions', '95'],
    ...[png.path, '--out', out],
  ]);
  png.deleteSync();
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

void main() {
  testWidgets('render Play graphics', (tester) async {
    await tester.runAsync(() async {
      await _loadFonts();
      final icon = await _load('assets/branding/icon.png');
      await _render('store/play/icon-512.png', 512, 512, (canvas) {
        _image(canvas, icon, const ui.Rect.fromLTWH(0, 0, 512, 512));
      });

      final mark = await _load('assets/branding/splash.png');
      await _render('store/play/feature-graphic.jpg', 1024, 500, (canvas) {
        _image(canvas, mark, const ui.Rect.fromLTWH(-15, -15, 530, 530));
        _text(canvas, 'Beth', const ui.Offset(480, 120), 500, 120);
        _text(
          canvas,
          'The setlist metronome\nthat listens',
          const ui.Offset(484, 275),
          500,
          40,
          color: _lavender,
          weight: ui.FontWeight.normal,
        );
      });

      for (final (i, (name, caption)) in _screenshots.indexed) {
        final shot = await _load('docs/screenshots/$name.png');
        final out = 'store/play/screenshots/${i + 1}-$name.jpg';
        await _render(out, 1080, 1920, (canvas) {
          _text(
            canvas,
            caption,
            const ui.Offset(40, 80),
            1000,
            76,
            align: ui.TextAlign.center,
          );
          const target = ui.Rect.fromLTWH(172, 360, 736, 1472);
          final frame = ui.RRect.fromRectAndRadius(
            target,
            const ui.Radius.circular(40),
          );
          canvas.drawRRect(frame.inflate(6), ui.Paint()..color = _lavender);
          canvas.save();
          canvas.clipRRect(frame);
          _image(canvas, shot, target);
          canvas.restore();
        });
      }
    });
  });
}
