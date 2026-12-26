import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/media.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/safe.dart';
import 'package:burrow/core/store.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' show Database;

import 'harness.dart';

/// Like the chip of a phone: keys stay inside, and this phone has its own.
class FakeChip implements Chip {
  final keys = <String, Uint8List>{};
  int runs = 0;

  @override
  Future<({String name, int rounds})> make() async {
    final name = toHex(randomBytes(4));
    keys[name] = randomBytes(32);
    return (name: name, rounds: 3);
  }

  @override
  Future<Uint8List> run(String name, Uint8List input, int rounds) async {
    runs++;
    var x = input;
    for (var i = 0; i < rounds; i++) {
      x = Uint8List.fromList(Hmac(sha256, keys[name]!).convert(x).bytes);
    }
    return x;
  }

  @override
  Future<void> keepOnly(String? name) async =>
      keys.removeWhere((k, _) => k != name);
}

/// Everything in the database, as somebody sees it who has its key.
String everything(Database db) {
  final out = StringBuffer();
  for (final t in db.select(
    "SELECT name FROM sqlite_master WHERE type = 'table'",
  )) {
    for (final r in db.select('SELECT * FROM ${t['name']}')) {
      for (final v in r.values) {
        out.writeln(v is Uint8List ? utf8.decode(v, allowMalformed: true) : v);
      }
    }
  }
  return out.toString();
}

void main() {
  late FakeChip chip;
  final waits = <Duration>[];

  setUp(() {
    Safe.chip = chip = FakeChip();
    Safe.memory = 64;
    waits.clear();
    Safe.pause = (d) async => waits.add(d);
  });
  tearDown(() => Safe.chip = null);

  test('Argon2id agrees with RFC 9106', () {
    Uint8List fill(int n, int v) => Uint8List(n)..fillRange(0, n, v);
    expect(
      toHex(
        stretch(
          fill(32, 1),
          fill(16, 2),
          32,
          3,
          lanes: 4,
          secret: fill(8, 3),
          extra: fill(12, 4),
        ),
      ),
      '0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659',
    );
  });

  test('a locked phone receives, and shows nothing', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Benjamin', [relay.url]);
    await befriend(a, b);
    final ab = b.engine.me, ba = a.engine.me;
    await b.engine.sendText(ba, 'an old secret');
    await until(() => a.texts(ab).contains('an old secret'));
    await a.engine.sendText(ab, 'my own words');
    await a.engine.react(a.newest(ab)!.id, '🦝');
    await a.engine.setDraft(ab, 'half a thought');
    await until(() => b.texts(ba).contains('my own words'));

    await a.engine.markRead(ab);

    await a.engine.setPassphrase('correct horse');
    expect(a.texts(ab), ['an old secret', 'my own words']);
    a.engine.lock();

    final heard = <Message>[];
    final sub = a.engine.incoming.listen(heard.add);
    await b.engine.sendText(ba, 'a new secret');
    await until(() => heard.isNotEmpty);
    // The other side learns that it arrived, and this one that it is there.
    await until(() => b.newest(ba)!.status == Delivery.delivered);
    expect(a.engine.chat(ab)!.title, 'Benjamin');
    expect(a.engine.chat(ab)!.unread, 1);
    await sub.cancel();

    // The rolling pen is all that is left in memory.
    a.engine.safe.dropPen();
    expect(a.texts(ab), ['', '', '']);
    expect(a.engine.draft(ab), '');
    final all = everything(a.engine.db);
    for (final s in ['secret', 'my own', 'half a', '🦝']) {
      expect(all.contains(s), isFalse, reason: s);
    }
    // The database works like this, so what was looked for could be found.
    expect(all, contains('Benjamin'));

    expect(await a.engine.unlock('wrong horse'), isFalse);
    expect(a.engine.safe.locked, isTrue);
    expect(await a.engine.unlock('correct horse'), isTrue);
    expect(a.texts(ab), ['an old secret', 'my own words', 'a new secret']);
    expect(a.engine.draft(ab), 'half a thought');
    expect(
      a.engine
          .messages(ab)
          .firstWhere((m) => m.body == 'my own words')
          .reactions[a.engine.me],
      '🦝',
    );
  });

  test('a restarted app is locked, and still receives', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final ab = b.engine.me, ba = a.engine.me;
    await a.engine.setPassphrase('correct horse');
    await a.goOffline();
    await b.engine.sendText(ba, 'while you were gone');
    a.comeOnline();
    expect(a.engine.safe.locked, isTrue);
    await until(() => a.engine.chat(ab)!.unread == 1);
    expect(await a.engine.unlock('correct horse'), isTrue);
    expect(a.texts(ab), contains('while you were gone'));
    // And writing works as before.
    await a.engine.sendText(ab, 'here again');
    await until(() => b.texts(ba).contains('here again'));
  });

  test('attachments wait for the passphrase', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final ab = b.engine.me, ba = a.engine.me;
    await a.engine.setPassphrase('correct horse');
    a.engine.lock();
    final data = Uint8List.fromList(utf8.encode('contents of a file ' * 5000));
    await b.engine.sendMedia(
      ba,
      Media(kind: MediaKind.file, name: 'plans.txt', size: data.length),
      data,
    );
    await until(() => a.engine.chat(ab)!.unread == 1);
    a.engine.safe.dropPen();
    expect(everything(a.engine.db), isNot(contains('plans.txt')));
    // The key to the pieces on the relay is sealed as well.
    final row = a.engine.db.select('SELECT sym, box_priv FROM media').single;
    expect(row['sym'], hasLength(greaterThan(32 + 64)));
    expect(row['box_priv'], isA<Uint8List>());

    await a.engine.unlock('correct horse');
    final id = a.newest(ab)!.id;
    await until(() => a.engine.mediaBytes(id) != null);
    expect(a.engine.mediaBytes(id), data);
    expect(a.newest(ab)!.media!.name, 'plans.txt');
    expect(everything(a.engine.db), isNot(contains('contents of')));
  });

  test('what was written waits while locked, the rest goes out', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final ab = b.engine.me, ba = a.engine.me;
    await a.engine.setPassphrase('correct horse');
    await b.goOffline();
    await a.goOffline();
    a.engine = Engine.load(openEncrypted(a.path, a.key))!;
    await a.engine.unlock('correct horse');
    await a.engine.sendText(ab, 'not sent yet');
    a.engine.lock();
    a.engine.safe.dropPen();
    a.engine.start();
    a.closed = false;
    b.comeOnline();
    await a.engine.setName('Aino the locked');
    await until(() => b.engine.contact(ba)!.name == 'Aino the locked');
    expect(b.texts(ba), isEmpty);
    await a.engine.unlock('correct horse');
    await until(() => b.texts(ba).contains('not sent yet'));
  });

  test('changing and removing the passphrase', () async {
    final a = Device('Aino', ['ws://127.0.0.1:1'], online: false);
    final db = a.engine.db;
    final g = a.engine.safe;
    expect(g.hasPassphrase, isFalse);
    // Without one there is nothing to lock.
    a.engine.lock();
    expect(g.locked, isFalse);
    final before = db.get('safe.key')!;

    await a.engine.setPassphrase('first passphrase');
    expect(db.get('safe.key'), isNull);
    final old = db.get('safe.box')!;
    expect(chip.keys, hasLength(1));
    // The key that lay in the database before opens nothing any more.
    db.put('safe.key', before);
    final thief = Safe(db);
    final sealed = g.sealText('x', 'words');
    expect(() => thief.openText('x', sealed), throwsFormatException);
    db.execute("DELETE FROM kv WHERE k = 'safe.key'");

    await a.engine.setPassphrase('second passphrase');
    expect(g.openText('x', sealed), 'words');
    a.engine.lock();
    expect(await a.engine.unlock('first passphrase'), isFalse);
    expect(await a.engine.unlock('second passphrase'), isTrue);
    expect(g.openText('x', sealed), 'words');
    // An old copy of the box needs a key that the chip no longer has.
    expect(chip.keys.keys.single, isNot((jsonDecode(old) as Map)['chip']));

    await a.engine.setPassphrase(null);
    expect(g.hasPassphrase, isFalse);
    expect(chip.keys, isEmpty);
    expect(Safe(db).openText('x', sealed), 'words');
    // Not even the encrypted file has any of it.
    expect(
      latin1.decode(File(a.path).readAsBytesSync()).contains('words'),
      isFalse,
    );
  });

  test('guessing', () async {
    final a = Device('Aino', ['ws://127.0.0.1:1'], online: false);
    await a.engine.setPassphrase('correct horse');
    a.engine.lock();
    for (var i = 0; i < 7; i++) {
      expect(await a.engine.unlock('guess $i'), isFalse);
    }
    expect(waits.map((w) => w.inSeconds), [2, 4]);
    // Starting again does not reset the count.
    expect(await Safe(a.engine.db).unlock('guess'), isFalse);
    expect(waits.last.inSeconds, 8);
    // Every guess goes through the chip, and another phone has another one.
    final runs = chip.runs;
    expect(await a.engine.unlock('correct horse'), isTrue);
    expect(chip.runs, runs + 1);
    a.engine.lock();
    chip.keys.updateAll((_, _) => randomBytes(32));
    expect(await a.engine.unlock('correct horse'), isFalse);
  });

  test('tampering shows', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final ab = b.engine.me;
    final x = await a.engine.sendText(ab, 'pay Ben 10');
    final y = await a.engine.sendText(ab, 'pay Ben 9000');
    final db = a.engine.db;
    // Swapped with another message, both sealed with the same pen.
    db.execute(
      'UPDATE messages SET body = (SELECT body FROM messages WHERE id = ?) WHERE id = ?',
      [y, x],
    );
    expect(a.engine.message(x)!.body, contains('damaged or changed'));
    expect(a.engine.message(y)!.body, 'pay Ben 9000');
    // One bit changed.
    final sealed =
        db.select('SELECT body FROM messages WHERE id = ?', [y]).first['body']
            as Uint8List;
    db.execute('UPDATE messages SET body = ? WHERE id = ?', [
      Uint8List.fromList(sealed)..[50] ^= 1,
      y,
    ]);
    expect(a.engine.message(y)!.body, contains('damaged or changed'));
  });

  test('locking during a change of the passphrase', () async {
    final a = Device('Aino', ['ws://127.0.0.1:1'], online: false);
    await a.engine.setPassphrase('first passphrase');
    final sealed = a.engine.safe.sealText('x', 'words');
    final change = a.engine.setPassphrase('second passphrase');
    a.engine.lock();
    await change;
    expect(a.engine.safe.locked, isTrue);
    expect(await a.engine.unlock('second passphrase'), isTrue);
    expect(a.engine.safe.openText('x', sealed), 'words');
  });

  test('messages for a group that is not known yet', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    await befriend(a, b);
    await a.engine.setPassphrase('correct horse');
    a.engine.lock();
    final g = await b.engine.createGroup('Hut', [a.engine.me]);
    await until(() => a.engine.group(g) != null);
    // As if the message had overtaken the announcement.
    a.engine.db.execute(
      'INSERT INTO held(grp, contact, payload, at) VALUES(?,?,?,?)',
      [
        g,
        b.engine.me,
        a.engine.safe.sealText(
          'held ${b.engine.me}',
          jsonEncode({
            't': 'msg',
            'g': g,
            'i': toHex(randomBytes(16)),
            'body': 'early bird',
            'at': 1,
          }),
        ),
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
    await a.engine.unlock('correct horse');
    expect(a.texts(g), contains('early bird'));
    expect(a.engine.db.select('SELECT * FROM held'), isEmpty);
  });

  test('an old copy and passphrase do not open newer messages', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final ab = b.engine.me;
    Set<String> pens() => {
      for (final r in a.engine.db.select('SELECT id FROM pens'))
        toHex(r['id'] as Uint8List),
    };
    String penOf(String id) => toHex(
      (a.engine.db.select('SELECT body FROM messages WHERE id = ?', [
                id,
              ]).single['body']
              as Uint8List)
          .sublist(0, 8),
    );
    await a.engine.setPassphrase('correct horse');
    final before = await a.engine.sendText(ab, 'before');
    final old = pens();
    expect(old, contains(penOf(before)));
    await a.engine.setPassphrase('battery staple');
    final after = await a.engine.sendText(ab, 'after');
    expect(old, isNot(contains(penOf(after))));
    expect(a.texts(ab), ['before', 'after']);
  });

  test('chats from before are sealed once', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final ab = b.engine.me;
    await a.engine.sendText(ab, 'from the old days');
    await a.engine.react(a.newest(ab)!.id, '👍');
    final data = Uint8List.fromList(utf8.encode('old file ' * 9000));
    final file = await a.engine.sendMedia(
      ab,
      Media(kind: MediaKind.file, name: 'old.txt', size: data.length),
      data,
    );
    await until(() => b.engine.mediaBytes(file) != null);
    await until(() => b.texts(a.engine.me).contains('from the old days'));
    await b.goOffline();
    final waiting = await a.engine.sendText(ab, 'still waiting');
    // Last, as sending clears it.
    await a.engine.setDraft(ab, 'old draft');
    await a.goOffline();

    // Back to how version 4 looked.
    final db = openEncrypted(a.path, a.key);
    unseal(db);
    expect(everything(db), contains('from the old days'));
    db.close();

    a.comeOnline();
    final all = everything(a.engine.db);
    for (final w in [
      'old days',
      'old draft',
      'old file',
      'old.txt',
      'still waiting',
      '👍',
    ]) {
      expect(all.contains(w), isFalse, reason: w);
    }
    expect(a.texts(ab), ['from the old days', 'still waiting']);
    expect(a.engine.mediaBytes(file), data);
    expect(a.engine.message(file)!.media!.name, 'old.txt');
    expect(a.engine.draft(ab), 'old draft');
    b.comeOnline();
    await until(() => b.texts(a.engine.me).contains('still waiting'));
    await until(() => a.engine.message(waiting)!.status == Delivery.delivered);
  });
}
