import 'dart:convert';
import 'dart:io';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/invite.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/relay_pool.dart';
import 'package:burrow/core/store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

void main() {
  test('a relay learns neither content nor identities', () async {
    final relay = await startRelay();
    final a = Device('Aino Korhonen', [relay.url]),
        b = Device('Benjamin Lee', [relay.url]);
    await befriend(a, b);
    await a.engine.sendText(b.engine.me, 'the secret plan');
    await b.engine.sendText(a.engine.me, 'understood');
    await until(() => a.texts(b.engine.me).contains('understood'));

    // Hello, two messages and their acknowledgements.
    await until(() => relay.dump().length >= 6);
    final events = relay.dump();
    final all = events.join('\n');
    for (final secret in [
      a.engine.me,
      b.engine.me,
      a.engine.me.substring(2),
      b.engine.me.substring(2),
      base64.encode(fromHex(a.engine.me)).substring(4, 40),
      // Long, since three letters turn up in ciphertext by chance.
      'Korhonen',
      'Benjamin',
      'secret plan',
    ]) {
      expect(all.contains(secret), isFalse, reason: secret);
    }
    final parsed = [for (final e in events) NostrEvent.fromJson(jsonDecode(e))];
    // Every sender key is used once, and both directions use other mailboxes.
    expect(parsed.map((e) => e.pubkey).toSet().length, parsed.length);
    expect(parsed.map((e) => e.tag('p')).toSet().length, 2);
  });

  test('replayed and forged events are ignored', () async {
    final relay = await startRelay(auth: false);
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await a.engine.sendText(b.engine.me, 'once');
    await until(() => b.texts(a.engine.me).isNotEmpty);
    final events = [
      for (final e in relay.dump()) NostrEvent.fromJson(jsonDecode(e)),
    ];

    // The recipient's own mailbox key lets us re-wrap old ciphertext under a
    // new event id, the strongest replay possible.
    final boxes = {
      for (final r in b.engine.db.select('SELECT pub, priv FROM mailboxes'))
        r['pub'] as String: r['priv'] as String,
    };
    final pool = RelayPool(
      onEvents: (_, _) async {},
      sinceFor: (_) => 0,
      onSynced: (_, _) {},
      onStatus: () {},
    );
    addTearDown(pool.close);
    var sent = 0;
    for (final e in events) {
      final priv = boxes[e.tag('p')];
      if (priv == null) continue;
      final inner = unwrap(e, priv);
      expect(await pool.publish([relay.url], wrap(inner, e.tag('p')!)), isTrue);
      final j = jsonDecode(inner) as Map<String, dynamic>;
      final c = base64.decode(j['c']);
      c[c.length ~/ 2] ^= 1;
      j['c'] = base64.encode(c);
      await pool.publish([relay.url], wrap(jsonEncode(j), e.tag('p')!));
      await pool.publish([relay.url], wrap('garbage', e.tag('p')!));
      sent++;
    }
    expect(sent, greaterThan(0));
    await a.engine.sendText(b.engine.me, 'still fine');
    await until(() => b.texts(a.engine.me).contains('still fine'));
    expect(b.texts(a.engine.me), ['once', 'still fine']);
  });

  test('an invite works once', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    final eve = Device('Eve', [relay.url]);
    final invite = Invite.parse(await a.engine.createInvite());
    await b.engine.acceptInvite(invite);
    await until(() => a.engine.contacts.length == 1);
    await eve.engine.acceptInvite(invite);
    await eve.engine.sendText(a.engine.me, 'let me in');
    await b.engine.sendText(a.engine.me, 'hello');
    await until(() => a.texts(b.engine.me).contains('hello'));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(a.engine.contacts.map((c) => c.name), ['B']);
    expect(a.engine.contact(eve.engine.me), isNull);
    expect(a.engine.db.select('SELECT 1 FROM prekeys'), isEmpty);
    expect(a.engine.db.select('SELECT 1 FROM signed_prekeys'), isEmpty);
  });

  test('invites reject every kind of tampering', () async {
    final a = Device('A', ['wss://relay.example'], online: false);
    final code = await a.engine.createInvite();
    final invite = Invite.parse('Join me: $code thanks');
    expect(invite.name, 'A');
    expect(invite.unknownRelays, ['wss://relay.example']);
    await expectLater(a.engine.acceptInvite(invite), throwsFormatException);
    final raw = base64Url.decode(
      base64Url.normalize(code.substring(Invite.prefix.length)),
    );
    for (var i = 0; i < raw.length; i += 7) {
      final bad = [...raw]..[i] ^= 1;
      expect(
        () => Invite.parse(Invite.prefix + base64Url.encode(bad)),
        throwsFormatException,
        reason: 'byte $i',
      );
    }
    for (final s in ['', 'supi:', 'supi:AAAA', 'burrow:AAAA', 'https://x.y']) {
      expect(() => Invite.parse(s), throwsFormatException);
    }
  });

  test('a removed contact cannot reach you', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await a.engine.removeContact(b.engine.me);
    await b.engine.sendText(a.engine.me, 'hello?');
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(a.engine.chats, isEmpty);
    expect(a.engine.contacts, isEmpty);
    // A new invite starts over.
    await b.engine.acceptInvite(Invite.parse(await a.engine.createInvite()));
    await b.engine.sendText(a.engine.me, 'again');
    await until(() => a.texts(b.engine.me).contains('again'));
  });

  test('safety numbers match on both sides', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final n = await a.engine.safetyNumber(b.engine.me);
    expect(n, matches(r'^\d{60}$'));
    expect(await b.engine.safetyNumber(a.engine.me), n);
  });

  test('the database is unreadable without its key', () async {
    final a = Device('Aino Virtanen', ['wss://relay.example'], online: false);
    await a.engine.createInvite();
    await a.goOffline();
    final bytes = latin1.decode(File(a.path).readAsBytesSync());
    expect(bytes.startsWith('SQLite format 3'), isFalse);
    for (final s in ['Aino', 'relay.example', 'CREATE TABLE']) {
      expect(bytes.contains(s), isFalse);
    }
    expect(() => openEncrypted(a.path, randomBytes(32)), throwsException);
    final db = openEncrypted(a.path, a.key);
    expect(db.get('name'), 'Aino Virtanen');
    db.close();
  });

  test('names cannot carry invisible or reversing characters', () {
    expect(Engine.cleanName('Ai\u202eno\u200b\n x'), 'Ai no x');
    expect(Engine.cleanName(' \u200b '), 'Unnamed');
    expect(utf8.encode(Engine.cleanName('👋' * 50)).length, 60);
  });

  test('relay addresses must be encrypted unless local', () {
    expect(normalizeRelay('wss://Relay.Example/'), 'wss://relay.example');
    expect(normalizeRelay('ws://relay.example'), isNull);
    expect(normalizeRelay('ws://192.168.1.4:7447'), 'ws://192.168.1.4:7447');
    expect(normalizeRelay('ws://10.evil.example'), isNull);
    expect(normalizeRelay('https://relay.example'), isNull);
    expect(normalizeRelay('wss://user:pw@relay.example'), isNull);
  });
}
