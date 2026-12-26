import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:audioplayers/audioplayers.dart';

import 'platform.dart';

/// What a phone does for calls and a computer leaves to the app.
class Desk {
  static AudioPlayer? _bell;

  /// Takes the same orders as Core.kt does. What only concerns phones, such as
  /// the screen at the ear, is ignored.
  static Future<void> call(String method, Object? arg) async {
    switch (method) {
      case 'ring':
        if (_bell != null) return;
        final p = _bell = AudioPlayer();
        await system.invokeMethod<void>('show');
        await p.setReleaseMode(ReleaseMode.loop);
        if (_bell == p) {
          await p.play(BytesSource(chime(), mimeType: 'audio/wav'));
        }
      case 'ringStop':
        final p = _bell;
        _bell = null;
        await p?.dispose();
    }
  }

  /// Two soft notes and a pause, as a WAV file.
  static Uint8List chime() {
    const rate = 22050, length = rate * 3;
    final b = ByteData(44 + length * 2);
    void text(int at, String s) {
      for (var i = 0; i < s.length; i++) {
        b.setUint8(at + i, s.codeUnitAt(i));
      }
    }

    text(0, 'RIFF');
    b.setUint32(4, 36 + length * 2, Endian.little);
    text(8, 'WAVEfmt ');
    b.setUint32(16, 16, Endian.little);
    b.setUint16(20, 1, Endian.little);
    b.setUint16(22, 1, Endian.little);
    b.setUint32(24, rate, Endian.little);
    b.setUint32(28, rate * 2, Endian.little);
    b.setUint16(32, 2, Endian.little);
    b.setUint16(34, 16, Endian.little);
    text(36, 'data');
    b.setUint32(40, length * 2, Endian.little);
    for (final (start, pitch) in [
      (0.0, 659.3),
      (0.35, 880.0),
      (0.9, 659.3),
      (1.25, 880.0),
    ]) {
      for (var i = 0; i < rate * 0.8; i++) {
        final at = (start * rate).round() + i, t = i / rate;
        final v =
            sin(2 * pi * pitch * t) * exp(-5 * t) * min(1, t * 100) * 9000;
        b.setInt16(
          44 + at * 2,
          (b.getInt16(44 + at * 2, Endian.little) + v.round()).clamp(
            -32768,
            32767,
          ),
          Endian.little,
        );
      }
    }
    return b.buffer.asUint8List();
  }
}
