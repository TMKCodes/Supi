import 'dart:io';

import 'package:burrow/desk.dart';
import 'package:burrow/lock.dart';
import 'package:burrow/platform.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  tearDown(() => onDesktop = false);

  test('a computer keeps the file that the user picked', () async {
    final dir = Directory.systemTemp.createTempSync('supi');
    addTearDown(() => dir.deleteSync(recursive: true));
    final f = File('${dir.path}/holiday.jpg')..writeAsStringSync('x');
    onDesktop = true;
    await dropCopy(f.path);
    expect(f.existsSync(), isTrue);
    onDesktop = false;
    await dropCopy(f.path);
    expect(f.existsSync(), isFalse);
    // Gone already is fine too.
    await dropCopy(f.path);
  });

  test('the lock counts time by whichever clock ran on', () {
    var ran = Duration.zero;
    var time = DateTime(2027);
    final idle = Idle(running: () => ran, time: () => time);
    const limit = Duration(minutes: 5);
    void pass(Duration a, Duration b) {
      idle.reset();
      ran += a;
      time = time.add(b);
    }

    pass(const Duration(minutes: 4), const Duration(minutes: 4));
    expect(idle.over(limit), isFalse);
    pass(limit, limit);
    expect(idle.over(limit), isTrue);
    // The computer slept, and one clock with it.
    pass(const Duration(seconds: 5), const Duration(hours: 1));
    expect(idle.over(limit), isTrue);
    // Someone set the clock back.
    pass(const Duration(minutes: 2), const Duration(hours: -1));
    expect(idle.over(limit), isTrue);
  });

  test('the ringtone is a sound file with sound in it', () {
    final wav = Desk.chime();
    expect(String.fromCharCodes(wav.take(4)), 'RIFF');
    expect(wav.skip(44).any((b) => b != 0), isTrue);
  });
}
