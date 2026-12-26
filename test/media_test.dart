import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/large.dart';
import 'package:burrow/core/media.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:sqlite3/sqlite3.dart';

import 'harness.dart';

Uint8List noise(int n) {
  final r = Random(n);
  return Uint8List.fromList([for (var i = 0; i < n; i++) r.nextInt(256)]);
}

Media file(Uint8List d, [String name = 'plan.pdf']) =>
    Media(kind: MediaKind.file, name: name, size: d.length);

Future<void> arrives(Device d, String chat, Uint8List data) => until(
  () {
    final m = d.newest(chat);
    final got = m == null ? null : d.engine.mediaBytes(m.id);
    return got != null && base64.encode(got) == base64.encode(data);
  },
  reason: 'attachment reaches ${d.name}',
  limit: const Duration(seconds: 20),
);

void main() {
  test('pieces: sizes, hashes and strangers', () {
    for (final n in [1, pieceBytes, pieceBytes + 1, 3 * pieceBytes]) {
      final d = noise(n);
      final box = NostrKey.generate(), key = randomBytes(32);
      final events = [
        for (var i = 0; i < pieceCount(n); i++)
          sealPiece(pieceOf(d, i), box.pub, key),
      ];
      // Relays commonly refuse events of 64 KB and more.
      for (final e in events) {
        expect(jsonEncode(e.toJson()).length, lessThan(65536));
      }
      events.insert(0, sealPiece(noise(50), box.pub, key));
      final got = openPieces(events, box.priv, key, hashPieces(d));
      expect([for (var i = 0; i < pieceCount(n); i++) ...got[i]!], d);
      expect(
        openPieces(events, NostrKey.generate().priv, key, hashPieces(d)),
        isEmpty,
      );
      // The mailbox key, which a quantum computer could find, is not enough.
      expect(
        openPieces(events, box.priv, randomBytes(32), hashPieces(d)),
        isEmpty,
      );
    }
  });

  test('photo size comes from the header', () {
    final jpg = img.encodeJpg(img.Image(width: 321, height: 123));
    expect(jpegSize(jpg), (321, 123));
    for (var i = 0; i < 40; i++) {
      jpegSize(jpg.sublist(0, i));
    }
    expect(jpegSize(noise(500)), isNull);
    expect(jpegSize(img.encodePng(img.Image(width: 5, height: 5))), isNull);
  });

  test('file names cannot deceive', () {
    expect(cleanFileName('../../etc/passwd'), 'passwd');
    expect(cleanFileName(r'C:\x\report.pdf'), 'report.pdf');
    expect(cleanFileName('photo\u202egpj.exe'), 'photogpj.exe');
    expect(cleanFileName('...'), 'file');
    expect(cleanFileName('${'a' * 300}.pdf'), hasLength(100));
    expect(cleanFileName('${'a' * 300}.pdf'), endsWith('.pdf'));
  });

  test('photo, voice message and file arrive intact', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final toB = b.engine.me, toA = a.engine.me;
    final photo = img.encodeJpg(img.Image(width: 64, height: 48));
    final id = await a.engine.sendMedia(
      toB,
      Media(
        kind: MediaKind.photo,
        name: 'photo.jpg',
        size: photo.length,
        width: 64,
        height: 48,
      ),
      photo,
      caption: 'The lake',
    );
    await arrives(b, toA, photo);
    final m = b.newest(toA)!;
    expect(m.kind, 'media');
    expect(m.body, 'The lake');
    expect(m.summary, 'Photo: The lake');
    expect((m.media!.width, m.media!.height), (64, 48));
    await until(() => a.engine.message(id)!.status == Delivery.delivered);
    await b.engine.markRead(toA);
    await until(() => a.engine.message(id)!.status == Delivery.read);

    // Reactions and replies work on attachments too.
    await b.engine.react(id, '👍');
    await until(() => a.newest(toB)!.reactions[toB] == '👍');

    final voice = noise(70000);
    await b.engine.sendMedia(
      toA,
      Media(
        kind: MediaKind.voice,
        name: 'voice.aac',
        size: voice.length,
        seconds: 7,
        bars: const [0, 5, 15],
      ),
      voice,
      replyTo: id,
    );
    await arrives(a, toB, voice);
    expect(a.newest(toB)!.media!.seconds, 7);
    expect(a.newest(toB)!.media!.bars, [0, 5, 15]);
    expect(a.newest(toB)!.replyTo, id);

    // The key to the one-time mailbox does not outlive its use.
    expect(
      a.engine.db.select('SELECT 1 FROM media WHERE box_priv IS NOT NULL'),
      isEmpty,
    );
  });

  test('a file of the largest size, split over a slow start', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await b.goOffline();
    final big = noise(maxMediaBytes);
    final id = await a.engine.sendMedia(b.engine.me, file(big), big);
    // Text does not wait behind the upload.
    final text = await a.engine.sendText(b.engine.me, 'meanwhile');
    await until(() => a.engine.message(text)!.status == Delivery.sent);
    expect(a.engine.message(id)!.status, Delivery.waiting);
    await until(
      () => a.engine.message(id)!.status == Delivery.sent,
      limit: const Duration(seconds: 60),
    );
    await a.goOffline();
    b.comeOnline();
    await until(() => b.engine.messages(a.engine.me).length >= 3);
    await until(
      () => b.engine.mediaBytes(id) != null,
      limit: const Duration(seconds: 60),
    );
    expect(b.engine.mediaBytes(id), big);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('continues after the relay was away', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await a.goOffline();
    // Written while offline, then the app is closed before anything is sent.
    a.engine = Engine.load(openEncrypted(a.path, a.key))!;
    final d = noise(100000);
    await a.engine.sendMedia(b.engine.me, file(d), d);
    await a.engine.close();
    a.comeOnline();
    await arrives(b, a.engine.me, d);
  });

  test('works when only one of two relays has it', () async {
    final r1 = await startRelay(), r2 = await startRelay(auth: false);
    final a = Device('A', [r1.url, r2.url]), b = Device('B', [r1.url, r2.url]);
    await befriend(a, b);
    await r1.stop();
    final d = noise(50000);
    await a.engine.sendMedia(b.engine.me, file(d), d);
    await arrives(b, a.engine.me, d);
  });

  test('groups share one sealed copy', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]),
        b = Device('B', [relay.url]),
        c = Device('C', [relay.url]);
    await befriend(a, b);
    await befriend(a, c);
    final g = await a.engine.createGroup('G', [b.engine.me, c.engine.me]);
    await until(() => b.engine.group(g) != null && c.engine.group(g) != null);
    final d = noise(90000);
    // B and C have only just been introduced, so this may have to wait.
    await b.engine.sendMedia(g, file(d), d);
    await arrives(a, g, d);
    await arrives(c, g, d);
    final box =
        b.engine.db.select('SELECT box FROM media').single['box'] as String;
    expect(relay.dump().where((e) => e.contains(box)), hasLength(3));
  });

  test('the relay learns nothing about an attachment', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final d = Uint8List.fromList(utf8.encode('SECRETCONTENT' * 6000));
    await a.engine.sendMedia(b.engine.me, file(d, 'salary.txt'), d);
    await arrives(b, a.engine.me, d);
    final seen = relay.dump().join();
    for (final s in [
      'salary',
      'SECRETCONTENT',
      base64.encode(utf8.encode('SECRETCONTENTSECRETCONTENT')).substring(4, 28),
      a.engine.me,
      b.engine.me,
    ]) {
      expect(seen, isNot(contains(s)));
    }
    // Nor does whoever finds the phone's storage.
    for (final f in a.dir.listSync().whereType<File>()) {
      expect(
        latin1.decode(f.readAsBytesSync()),
        isNot(contains('SECRETCONTENT')),
      );
    }
  });

  test('deleting removes the attachment on both phones', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final d = noise(40000);
    final id = await a.engine.sendMedia(b.engine.me, file(d), d);
    await arrives(b, a.engine.me, d);
    await a.engine.deleteForEveryone(id);
    await until(() => b.engine.message(id)!.kind == 'deleted');
    for (final x in [a, b]) {
      expect(x.engine.db.select('SELECT 1 FROM media'), isEmpty);
      expect(x.engine.db.select('SELECT 1 FROM uploads'), isEmpty);
    }
  });

  test('disappearing attachments disappear', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await a.engine.setTimer(b.engine.me, 2);
    final d = noise(1000);
    await a.engine.sendMedia(b.engine.me, file(d), d);
    await arrives(b, a.engine.me, d);
    await b.engine.markRead(a.engine.me);
    await until(
      () => [
        a,
        b,
      ].every((x) => x.engine.db.select('SELECT 1 FROM media').isEmpty),
    );
  });

  test('misleading attachments are refused', () async {
    final photo = img.encodeJpg(img.Image(width: 10, height: 10));
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final lie = Media(
      kind: MediaKind.photo,
      name: 'x.jpg',
      size: photo.length,
      width: 20,
      height: 10,
    );
    // The sending app refuses, so change the message on its way out.
    expect(
      () => a.engine.sendMedia(b.engine.me, lie, photo),
      throwsArgumentError,
    );
    await a.goOffline();
    a.engine = Engine.load(openEncrypted(a.path, a.key))!;
    final id = await a.engine.sendMedia(
      b.engine.me,
      Media(
        kind: MediaKind.photo,
        name: 'x.jpg',
        size: photo.length,
        width: 10,
        height: 10,
      ),
      photo,
    );
    final what = 'out ${b.engine.me} $id';
    final row = a.engine.db.select('SELECT payload FROM outbox WHERE msg = ?', [
      id,
    ]).single;
    final payload =
        jsonDecode(a.engine.safe.openText(what, row['payload'])!) as Map;
    (payload['media'] as Map)['w'] = 20;
    a.engine.db.execute('UPDATE outbox SET payload = ? WHERE msg = ?', [
      a.engine.safe.sealText(what, jsonEncode(payload)),
      id,
    ]);
    await a.engine.close();
    a.comeOnline();
    await until(() => b.newest(a.engine.me)?.media?.state == MediaState.gone);
    expect(b.engine.mediaBytes(id), isNull);

    for (final bad in [
      {'k': 'file', 'name': 'x', 'size': maxLargeBytes + 1},
      {'k': 'voice', 'name': 'x', 'size': maxMediaBytes + 1},
      {'k': 'file', 'name': 'x', 'size': 0},
      {'k': 'photo', 'name': 'x', 'size': 9, 'w': 99999, 'h': 1},
      {'k': 'program', 'name': 'x', 'size': 9},
    ]) {
      expect(() => Media.fromJson(bad), throwsA(anything));
    }
  });

  test('chats from the first version are kept', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await a.engine.sendText(b.engine.me, 'from before');
    await until(() => b.texts(a.engine.me).isNotEmpty);
    await b.goOffline();
    // The other phone has not been updated for long either.
    a.engine.db.execute('DELETE FROM epochs');
    // Take the database back to how the first version left it.
    final db = sqlite3.open(b.path)
      ..execute("PRAGMA cipher = 'chacha20'")
      ..execute("PRAGMA key = \"raw:${toHex(b.key)}\"");
    unseal(db);
    db
      ..execute('DROP TABLE epochs')
      ..execute('DROP TABLE asks')
      ..execute('ALTER TABLE outbox DROP COLUMN early')
      ..execute('DROP TABLE pictures')
      ..execute('DROP TABLE uploads')
      ..execute('DROP TABLE media')
      ..execute('PRAGMA user_version = 1');
    db.close();
    b.comeOnline();
    expect(b.texts(a.engine.me), ['from before']);
    final d = noise(5000);
    await a.engine.sendMedia(b.engine.me, file(d), d);
    await arrives(b, a.engine.me, d);
  });
}
