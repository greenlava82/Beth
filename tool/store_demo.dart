// Beth with invented songs and a synthesized drum track instead of the mic,
// for taking store screenshots without playing anything aloud. The UI and
// tempo detection are the real ones. Nothing is saved on the device.
//
//   flutter build ios --simulator --debug -t tool/store_demo.dart
//
// The drums follow _tempos: on tempo for the first song, then rushing.
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:beth/main.dart';
import 'package:beth/playlist.dart';
import 'package:flutter/widgets.dart';
import 'package:record/record.dart';
// Part of `record`; the demo replaces its platform side.
// ignore: depend_on_referenced_packages
import 'package:record_platform_interface/record_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

// (BPM, seconds), repeated.
const _tempos = [(118.0, 70.0), (121.5, 40.0)];

double _bpmAt(double time) {
  final cycle = _tempos.fold(0.0, (sum, t) => sum + t.$2);
  var rest = time % cycle;
  for (final (bpm, seconds) in _tempos) {
    if (rest < seconds) return bpm;
    rest -= seconds;
  }
  return _tempos.first.$1;
}

/// A rock beat as 16-bit mono PCM: kick on 1 and 3, snare on 2 and 4, hats
/// on eighths.
class _Drums {
  _Drums(this.sampleRate);
  final int sampleRate;
  final _random = math.Random(1);
  int _sample = 0;
  double _beat = 0;

  Uint8List next(int count) {
    final pcm = Int16List(count);
    for (var i = 0; i < count; i++) {
      final bpm = _bpmAt(_sample / sampleRate);
      final inBeat = _beat % 1;
      final t = inBeat * 60 / bpm;
      final hatT = (inBeat % 0.5) * 60 / bpm;
      final noise = _random.nextDouble() * 2 - 1;
      var v = 0.15 * noise * math.exp(-hatT * 80);
      if (_beat.floor().isEven) {
        // Integral of a pitch falling from 150 to 50 Hz.
        final phase = 50 * t + 100 / 30 * (1 - math.exp(-t * 30));
        v += 0.7 * math.sin(2 * math.pi * phase) * math.exp(-t * 12);
      } else {
        v +=
            0.5 *
            (0.6 * noise + 0.4 * math.sin(2 * math.pi * 190 * t)) *
            math.exp(-t * 25);
      }
      pcm[i] = (v.clamp(-1.0, 1.0) * 32767).round();
      _beat += bpm / 60 / sampleRate;
      _sample++;
    }
    return pcm.buffer.asUint8List();
  }
}

class _DemoRecorder extends RecordPlatform {
  @override
  Future<void> create(String recorderId) async {}

  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async =>
      true;

  @override
  Stream<RecordState> onStateChanged(String recorderId) => const Stream.empty();

  @override
  Future<Stream<Uint8List>> startStream(
    String recorderId,
    RecordConfig config,
  ) async {
    final drums = _Drums(config.sampleRate);
    final clock = Stopwatch()..start();
    var sent = 0;
    return Stream.periodic(const Duration(milliseconds: 50), (_) {
      final due = clock.elapsedMicroseconds * config.sampleRate ~/ 1000000;
      final count = due - sent;
      sent = due;
      return drums.next(count);
    });
  }

  @override
  Future<String?> stop(String recorderId) async => null;

  @override
  Future<void> dispose(String recorderId) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  WidgetsApp.debugAllowBannerOverride = false;
  RecordPlatform.instance = _DemoRecorder();
  // ignore: invalid_use_of_visible_for_testing_member
  SharedPreferences.setMockInitialValues({
    'playlists': encodePlaylists([
      Playlist('Friday Gig', [
        SetlistItem('Paper Lanterns', 118, durationSeconds: 232),
        SetlistItem('Slow River Home', 84, durationSeconds: 266),
        SetlistItem('Neon Weather', 126, durationSeconds: 215),
        SetlistItem('Back Porch Radio', 102, durationSeconds: 248),
        SetlistItem('Last Train Shuffle', 138, durationSeconds: 221),
      ]),
      Playlist('Acoustic Set', [SetlistItem('Harbour Lights', 92)]),
      Playlist('Rehearsal', [SetlistItem('New Idea', 110)]),
    ]),
  });
  runApp(const BethApp());
}
