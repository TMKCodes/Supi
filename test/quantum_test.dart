import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:burrow/core/invite.dart';
import 'package:burrow/core/mini_relay.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/quantum.dart';
import 'package:burrow/core/store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pqcrypto/pqcrypto.dart' show PqcKem;

import 'harness.dart';

/// What an attacker reads who has every elliptic curve key, as a quantum
/// computer would give them: the contents of all envelopes on the relay.
List<Map<String, dynamic>> broken(MiniRelay relay, List<Device> devices) {
  final keys = {
    for (final d in devices)
      for (final r in d.engine.db.select('SELECT pub, priv FROM mailboxes'))
        r['pub'] as String: r['priv'] as String,
  };
  return [
    for (final j in relay.dump())
      if (NostrEvent.fromJson(jsonDecode(j) as Map<String, dynamic>)
          case final e)
        if (keys[e.tag('p')] case final priv?)
          jsonDecode(unwrap(e, priv)) as Map<String, dynamic>,
  ];
}

void main() {
  test('ML-KEM-1024 agrees with OpenSSL', () {
    final cases = jsonDecode(
      File('test/mlkem1024.openssl.json').readAsStringSync(),
    ) as List;
    expect(cases, hasLength(6));
    for (final c in cases) {
      final (pub, priv) = PqcKem.kyber1024.generateKeyPair(
        fromHex(c['seed'] as String),
      );
      expect(toHex(pub), c['pub']);
      final ct = fromHex(c['ct'] as String);
      expect(toHex(Quantum.decapsulate(priv, ct)), c['ss']);
      // A damaged one gives an unrelated secret, the same one everywhere.
      final bad = Uint8List.fromList(ct)..[c['flip'] as int] ^= 1;
      expect(toHex(Quantum.decapsulate(priv, bad)), c['flipped']);
    }
  });

  test('ChaCha20 and HKDF match their standards', () {
    // RFC 8439, section 2.4.2, whose block counter starts at one instead of
    // zero, so 64 bytes go in front.
    final text = utf8.encode(
      "Ladies and Gentlemen of the class of '99: If I could offer you "
      'only one tip for the future, sunscreen would be it.',
    );
    final out = chacha20(
      Uint8List.fromList([for (var i = 0; i < 32; i++) i]),
      fromHex('000000000000004a00000000'),
      Uint8List.fromList([...Uint8List(64), ...text]),
    ).sublist(64);
    expect(toHex(out.sublist(0, 16)), '6e2e359a2568f98041ba0728dd0d6981');
    expect(toHex(out.sublist(out.length - 8)), '8eedf2785e42874d');
    // RFC 5869, test case 1.
    expect(
      toHex(
        Quantum.hkdf(
          ikm: Uint8List(22)..fillRange(0, 22, 0x0b),
          salt: fromHex('000102030405060708090a0b0c'),
          info: fromHex('f0f1f2f3f4f5f6f7f8f9'),
          length: 42,
        ),
      ),
      '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865',
    );
  });

  test('any change is noticed', () {
    final key = randomBytes(32);
    for (var n = 0; n < 300; n++) {
      final d = randomBytes(n);
      expect(Quantum.open(key, 'c', Quantum.seal(key, 'c', d)), d);
    }
    final s = Quantum.seal(key, 'c', [1, 2, 3]);
    expect(s, hasLength(3 + Quantum.overhead));
    expect(Quantum.open(key, 'c', s), [1, 2, 3]);
    expect(Quantum.seal(key, 'c', [1, 2, 3]), isNot(s));
    for (var i = 0; i < s.length; i++) {
      final bad = Uint8List.fromList(s)..[i] ^= 1;
      expect(() => Quantum.open(key, 'c', bad), throwsA(anything));
    }
    expect(() => Quantum.open(key, 'd', s), throwsA(anything));
    expect(() => Quantum.open(randomBytes(32), 'c', s), throwsA(anything));
    expect(() => Quantum.open(key, 'c', Uint8List(20)), throwsA(anything));
  });

  test('nothing the user writes depends on elliptic curves alone', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final toB = b.engine.me, toA = a.engine.me;
    final setup = broken(relay, [a, b]).where((e) => e['q'] == null).length;
    // The greeting, and acknowledgements until the keys were there.
    expect(setup, inInclusiveRange(1, 3));

    await a.engine.sendText(toB, 'one');
    final id = await b.engine.sendText(toA, 'two');
    await until(() => a.texts(toB).length == 2 && b.texts(toA).length == 2);
    await a.engine.react(id, '👍');
    await a.engine.setName('Other name');
    await a.engine.markRead(toB);
    await until(() => b.engine.message(id)!.status == Delivery.read);
    await until(() => b.engine.contact(toA)!.name == 'Other name');

    final seen = broken(relay, [a, b]);
    expect(seen.where((e) => e['q'] == null), hasLength(setup));
    expect(seen.length, greaterThan(setup + 5));
    for (final e in seen.where((e) => e['q'] != null)) {
      // Not even the kind of Signal message shows, only the sealed bytes.
      expect(
        e.keys.toSet().difference({'s', 'q', 'c', 'ct', 'kid', 'base'}),
        isEmpty,
      );
    }
  });

  test('messages wait for the keys, in both directions', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    final code = await a.engine.createInvite();
    await a.goOffline();
    await b.engine.acceptInvite(Invite.parse(code));
    final toA = a.engine.me, toB = b.engine.me;
    final early = await b.engine.sendText(toA, 'early');
    await until(() => relay.dump().isNotEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(relay.dump(), hasLength(1));
    expect(b.engine.message(early)!.status, Delivery.waiting);
    expect(b.engine.isQuantumSafe(toA), isFalse);
    await b.goOffline();

    // The inviter can write at once, although the other phone is off.
    a.comeOnline();
    await until(() => a.engine.isQuantumSafe(toB));
    final reply = await a.engine.sendText(toB, 'reply');
    await until(() => a.engine.message(reply)!.status == Delivery.sent);
    await a.goOffline();

    b.comeOnline();
    await until(() => b.texts(toA).contains('reply'));
    await until(() => b.engine.message(early)!.status == Delivery.sent);
    a.comeOnline();
    await until(() => a.texts(toB).contains('early'));
  });

  test('keys are replaced, and old ones forgotten', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final toB = b.engine.me, toA = a.engine.me;
    List<String> epochs(Device d) => [
      for (final r in d.engine.db.select('SELECT id FROM epochs ORDER BY n'))
        r['id'] as String,
    ];
    expect(epochs(a), epochs(b));
    final week = const Duration(days: 8).inMilliseconds;
    for (var round = 2; round <= 3; round++) {
      a.engine.db.execute('UPDATE epochs SET created = created - $week');
      await a.engine.sendText(toB, 'round $round');
      await until(() => epochs(b).length == round);
      await until(() => epochs(a).length == round);
      expect(epochs(a), epochs(b));
      final r = await b.engine.sendText(toA, 'reply $round');
      await until(() => b.engine.message(r)!.status == Delivery.delivered);
    }
    // Every period has its own key, built on the one before.
    final rows = a.engine.db.select('SELECT * FROM epochs ORDER BY n');
    expect({for (final r in rows) toHex(r['key'] as Uint8List)}, hasLength(3));
    expect(rows[1]['base'], rows[0]['id']);
    expect(rows[2]['base'], rows[1]['id']);

    // Both sides asking at once does no harm.
    for (final d in [a, b]) {
      d.engine.db.execute('UPDATE epochs SET created = created - $week');
    }
    await Future.wait([
      a.engine.sendText(toB, 'both a'),
      b.engine.sendText(toA, 'both b'),
    ]);
    await until(
      () => a.texts(toB).contains('both b') && b.texts(toA).contains('both a'),
    );
    await until(() => epochs(a).length == 5 && epochs(b).length == 5);
    await a.engine.sendText(toB, 'fine');
    await b.engine.sendText(toA, 'here too');
    await until(
      () => a.texts(toB).contains('here too') && b.texts(toA).contains('fine'),
    );

    final old = epochs(a);
    a.engine.db
      ..execute('UPDATE epochs SET created = 1')
      ..put('swept', '0');
    a.engine.sweep();
    // The newest stays, and may already have been followed by another.
    await until(() => !old.take(4).any(epochs(a).contains));
    expect(epochs(a), contains(old.last));
  });

  test('chats from before this layer upgrade by themselves', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final toB = b.engine.me, toA = a.engine.me;
    await a.engine.sendText(toB, 'before');
    await until(() => b.texts(toA).isNotEmpty);
    await a.goOffline();
    await b.goOffline();
    for (final d in [a, b]) {
      openEncrypted(d.path, d.key)
        ..execute('DELETE FROM epochs')
        ..execute('DELETE FROM asks')
        ..close();
    }
    // One is updated first, and its question never gets an answer.
    a.comeOnline();
    a.engine.db.execute("DELETE FROM outbox WHERE payload LIKE '%\"ask\"%'");
    await a.engine.sendText(toB, 'waits');
    b.comeOnline();
    await until(() => b.texts(toA).contains('waits'));
    await b.engine.sendText(toA, 'after');
    await until(() => a.texts(toB).contains('after'));
    expect(a.texts(toB), ['before', 'waits', 'after']);
  });

  test('a forged key exchange changes nothing', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final toB = b.engine.me, toA = a.engine.me;
    final box =
        b.engine.db.select('SELECT pub FROM mailboxes').first['pub'] as String;
    final before = b.engine.db.select('SELECT id, key FROM epochs').toString();
    final (pub, _) = Quantum.generate();
    final (ct, shared) = Quantum.encapsulate(pub);
    final socket = await WebSocket.connect(relay.url);
    for (final env in [
      {
        's': 1,
        'q': Quantum.idOf(ct),
        'ct': base64.encode(ct),
        'kid': Quantum.idOf(pub),
        'base': '',
        'c': base64.encode(Quantum.seal(shared, 'x', [1, 2, 3])),
      },
      {'s': 1, 'q': 'nonsense', 'c': 'AAAA'},
      {'s': 1, 'q': 7},
    ]) {
      socket.add(jsonEncode(['EVENT', wrap(jsonEncode(env), box).toJson()]));
    }
    await a.engine.sendText(toB, 'still fine');
    await until(() => b.texts(toA).contains('still fine'));
    await socket.close();
    expect(b.engine.db.select('SELECT id, key FROM epochs').toString(), before);
  });
}
