import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/large.dart';
import 'package:burrow/core/media.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/safe.dart';
import 'package:burrow/film.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'harness.dart';

Uint8List noise(int n) {
  final r = Random(n);
  return Uint8List.fromList([for (var i = 0; i < n; i++) r.nextInt(256)]);
}

/// Comes in parts of odd sizes, as from a file.
Stream<List<int>> onDisk(Uint8List d) async* {
  for (var i = 0; i < d.length; i += 65000) {
    yield d.sublist(i, min(d.length, i + 65000));
  }
}

final still = img.encodeJpg(img.Image(width: 160, height: 90));

Media video(Uint8List d) => Media(
  kind: MediaKind.video,
  name: 'video.mp4',
  size: d.length,
  width: 1280,
  height: 720,
  seconds: 61,
  poster: still,
);

Future<Uint8List?> whole(Device d, String id, int size) async {
  final out = BytesBuilder();
  while (out.length < size) {
    final p = await d.engine.readLarge(id, out.length, size);
    if (p == null) return null;
    out.add(p);
  }
  return out.toBytes();
}

Future<void> ready(Device d, String id) => until(
  () => d.engine.message(id)?.media?.state == MediaState.ready,
  reason: 'it reaches ${d.name}',
  limit: const Duration(seconds: 50),
);

int pieces(Device d) =>
    d.engine.db.select('SELECT count(*) n FROM pieces').first['n'] as int;

void main() {
  test('pieces: sizes, strangers and forgeries', () {
    final pen = (randomBytes(8), randomBytes(32));
    final seed = randomBytes(32);
    for (final size in [1, largePiece, largePiece + 1, 3 * largePiece - 7]) {
      final d = noise(size);
      final parts = [
        for (var n = 1; n <= largeCount(size); n++)
          d.sublist(
            (n - 1) * largePiece,
            (n - 1) * largePiece + largeLength(size, n),
          ),
      ];
      final stored = storePieces('m', 1, parts, pen);
      final list = Uint8List.fromList([for (final s in stored) ...s.$1]);
      final root = listRoot(list);
      expect(root.length, listCount(size) * 32);
      final events = envelopes('m', 1 - listCount(size), [
        for (final (i, p) in listParts(list).indexed.toList().reversed)
          (pen.$2, Safe.sealWith(pen, 'piece m ${-i}', p)),
        for (final s in stored) (pen.$2, s.$2),
      ], seed);
      // Some relays refuse envelopes of more than 32768 bytes.
      for (final e in events) {
        expect(jsonEncode(e.toJson()).length, lessThan(32500));
        expect(e.signatureIsValid, isTrue);
      }
      events.shuffle();
      expect(findList(events, seed, size, root), list);
      expect(findList(events, randomBytes(32), size, root), isNull);
      expect(findList(events, seed, size, randomBytes(32)), isNull);

      // Someone else in the group knows the key and sends other contents.
      final other = [for (final p in parts) noise(p.length + 1).sublist(1)];
      final fakes = envelopes('m', 1, [
        for (final s in storePieces('m', 1, other, pen)) (pen.$2, s.$2),
      ], seed);
      final all = {for (var n = 1; n <= parts.length; n++) n};
      Map<int, Uint8List> take(List<NostrEvent> e, Uint8List s) =>
          takePieces('m', e, all, s, size, list, pen);
      final got = take([...fakes, ...events], seed);
      expect([
        for (var n = 1; n <= parts.length; n++)
          ...loadPieces('m', n, [(pen.$2, got[n]!)]).single,
      ], d);
      expect(take(fakes, seed), isEmpty);
      expect(take(events, randomBytes(32)), isEmpty);
    }
    // A long list takes several, which are checked one by one.
    const size = 1500 * largePiece;
    final list = noise(1500 * 32), root = listRoot(list);
    expect((listCount(size), root.length), (3, 96));
    List<NostrEvent> send(Uint8List list) => envelopes('m', -2, [
      for (final (i, p) in listParts(list).indexed.toList().reversed)
        (pen.$2, Safe.sealWith(pen, 'piece m ${-i}', p)),
    ], seed);
    final real = send(list), fake = send(noise(1500 * 32 + 1).sublist(1));
    expect(findList([...fake, ...real], seed, size, root), list);
    expect(findList(real.sublist(1), seed, size, root), isNull);
    expect(findList(fake, seed, size, root), isNull);
    // The message that carries its hashes stays small.
    expect(listCount(maxLargeBytes), lessThan(5));
  });

  test(
    'a video arrives, and can be read from anywhere',
    () async {
      final relay = await startRelay();
      final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
      await befriend(a, b);
      final d = noise(3 * 1000 * 1000);
      final seen = <double>[];
      final id = await a.engine.sendLarge(
        b.engine.me,
        video(d),
        onDisk(d),
        caption: 'The lake',
        onProgress: (p) {
          seen.add(p);
          return true;
        },
      );
      expect(seen.last, 1);
      expect(a.engine.progress(id), isNotNull);
      // Text and small things do not wait behind it.
      final text = await a.engine.sendText(b.engine.me, 'meanwhile');
      await until(() => a.engine.message(text)!.status == Delivery.delivered);
      await until(
        () => b.engine.message(id) != null,
        limit: const Duration(seconds: 40),
      );
      final m = b.engine.message(id)!;
      expect(m.summary, 'Video: The lake');
      expect((m.media!.width, m.media!.seconds), (1280, 61));
      expect(m.media!.poster, still);
      await ready(b, id);
      for (final x in [a, b]) {
        expect(await whole(x, id, d.length), d);
        expect(
          await x.engine.readLarge(id, 100000, 100010),
          d.sublist(100000, 100010),
        );
        expect(
          await x.engine.readLarge(id, d.length - 3, d.length + 99),
          d.sublist(d.length - 3),
        );
        expect(await x.engine.readLarge(id, d.length, d.length + 1), isNull);
        expect(x.engine.progress(id), isNull);
      }
      // The key does not outlive its use.
      expect(b.engine.db.select('SELECT sym FROM media').single['sym'], isNull);

      await a.engine.deleteForEveryone(id);
      await until(() => b.engine.message(id)!.kind == 'deleted');
      expect((pieces(a), pieces(b)), (0, 0));
    },
    timeout: const Timeout(Duration(minutes: 2)),
    tags: 'slow',
  );

  test('the player gets any part, and strangers get nothing', () async {
    final a = Device('A', ['ws://127.0.0.1:1'], online: false);
    final d = noise(400000);
    a.engine.db.execute("INSERT INTO chats(id, created) VALUES('x', 0)");
    final id = await a.engine.sendLarge('x', video(d), onDisk(d));
    final s = await FilmServer.open(a.engine, id, d.length);
    final http = HttpClient();
    addTearDown(() async {
      http.close(force: true);
      await s.close();
    });
    Future<(int, List<int>, String?)> get(Uri u, [String? range]) async {
      final q = await http.getUrl(u);
      if (range != null) q.headers.set('range', range);
      final r = await q.close();
      final body = await r.fold(<int>[], (b, p) => b..addAll(p));
      return (r.statusCode, body, r.headers.value('content-range'));
    }

    final n = d.length;
    var (code, body, range) = await get(s.address);
    expect((code, range), (200, null));
    expect(body, d);
    for (final (ask, from, to) in [
      ('bytes=0-', 0, n),
      ('bytes=50000-99999', 50000, 100000),
      ('bytes=399990-999999', 399990, n),
      ('bytes=-7', n - 7, n),
    ]) {
      (code, body, range) = await get(s.address, ask);
      expect((code, range), (206, 'bytes $from-${to - 1}/$n'));
      expect(body, d.sublist(from, to));
    }
    (code, body, range) = await get(s.address, 'bytes=$n-');
    expect((code, body.length), (416, 0));
    for (final path in ['/', '${s.address.path}0', '']) {
      (code, body, range) = await get(s.address.replace(path: path));
      expect((code, body.length), (404, 0));
    }
  });

  test(
    'goes on where it stopped, on both sides',
    () async {
      final relay = await startRelay();
      final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
      await befriend(a, b);
      await b.goOffline();
      final d = noise(3 * 1000 * 1000);
      final id = await a.engine.sendLarge(b.engine.me, video(d), onDisk(d));
      int done() =>
          a.engine.db.select('SELECT max(done) n FROM uploads').first['n']
              as int? ??
          0;
      await until(() => done() > 10, limit: const Duration(seconds: 20));
      await a.goOffline();
      final before = relay.dump().length;
      a.comeOnline();
      expect(done(), greaterThan(10));
      await until(
        () => a.engine.message(id)!.status == Delivery.sent,
        limit: const Duration(seconds: 40),
      );
      // Nothing but the batch that was under way was sent twice.
      expect(before, greaterThan(10));
      expect(relay.dump().length, lessThan(largeCount(d.length) + 30));
      b.comeOnline();
      await until(() => pieces(b) > 5, limit: const Duration(seconds: 20));
      await b.goOffline();
      b.comeOnline();
      expect(pieces(b), greaterThan(5));
      await ready(b, id);
      expect(await whole(b, id, d.length), d);
    },
    timeout: const Timeout(Duration(minutes: 2)),
    tags: 'slow',
  );

  test(
    'one of two relays fails halfway',
    () async {
      final r1 = await startRelay(), r2 = await startRelay(auth: false);
      final a = Device('A', [r1.url, r2.url]),
          b = Device('B', [r1.url, r2.url]);
      await befriend(a, b);
      final d = noise(2500000);
      final id = await a.engine.sendLarge(b.engine.me, video(d), onDisk(d));
      await until(() => (a.engine.progress(id) ?? 1) > 0.1);
      await r1.stop();
      await ready(b, id);
      expect(await whole(b, id, d.length), d);
    },
    timeout: const Timeout(Duration(minutes: 2)),
    tags: 'slow',
  );

  test('a very large one waits for the user', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final usual = autoLoadBytes;
    autoLoadBytes = 2500000;
    addTearDown(() => autoLoadBytes = usual);
    final d = Uint8List(autoLoadBytes + 1)..[7] = 7;
    final id = await a.engine.sendLarge(
      b.engine.me,
      Media(kind: MediaKind.file, name: 'plan.zip', size: d.length),
      onDisk(d),
    );
    await until(
      () => b.engine.message(id) != null,
      limit: const Duration(seconds: 60),
    );
    expect(b.engine.message(id)!.media!.state, MediaState.offered);
    expect(pieces(b), 0);
    await b.engine.loadLarge(id);
    await ready(b, id);
    expect(await whole(b, id, d.length), d);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('locked: nothing can be read, and loading waits', () async {
    Safe.memory = 64;
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await b.engine.setPassphrase('correct horse');
    b.engine.lock();
    final d = Uint8List.fromList(utf8.encode('SECRETFILM' * 210000));
    final id = await a.engine.sendLarge(b.engine.me, video(d), onDisk(d));
    await until(
      () => b.engine.message(id) != null,
      limit: const Duration(seconds: 30),
    );
    expect(await b.engine.readLarge(id, 0, 9), isNull);
    await b.engine.unlock('correct horse');
    await ready(b, id);
    expect(await whole(b, id, d.length), d);
    b.engine.lock();
    expect(await b.engine.readLarge(id, 0, 9), isNull);
    for (final r in b.engine.db.select('SELECT data FROM pieces')) {
      expect(latin1.decode(r['data'] as List<int>), isNot(contains('SECRET')));
    }
    expect(relay.dump().join(), isNot(contains('SECRET')));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('stopping leaves nothing behind', () async {
    final a = Device('A', ['ws://127.0.0.1:1'], online: false);
    final b = Device('B', ['ws://127.0.0.1:1'], online: false);
    final invite = await b.engine.createInvite();
    expect(invite, isNotEmpty);
    final d = noise(1000000);
    await expectLater(
      a.engine.sendLarge('x', video(d), onDisk(d), onProgress: (_) => false),
      throwsA(isA<Cancelled>()),
    );
    expect(pieces(a), 0);
    for (final n in [999999, 1000001]) {
      await expectLater(
        a.engine.sendLarge('x', video(noise(n)), onDisk(d)),
        throwsArgumentError,
      );
      expect(pieces(a), 0);
    }
  });

  test('what is said about a video is checked', () {
    final good = video(noise(10)).toJson();
    expect(Media.fromJson(good).poster, still);
    for (final (k, v) in [
      ('size', maxLargeBytes + 1),
      ('w', 0),
      ('h', 9999),
      ('still', base64.encode(noise(500))),
      ('still', base64.encode(img.encodeJpg(img.Image(width: 900, height: 9)))),
    ]) {
      expect(() => Media.fromJson({...good, k: v}), throwsFormatException);
    }
    for (final (seed, root, size) in [
      (31, 32, 1),
      (32, 31, 1),
      (32, 64, 1),
      (32, 32, maxLargeBytes),
    ]) {
      expect(
        () => largeSecrets({
          'seed': base64.encode(noise(seed)),
          'root': base64.encode(noise(root)),
        }, size),
        throwsFormatException,
      );
    }
  });
}
