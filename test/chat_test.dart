import 'package:burrow/core/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' show SqliteException;

import 'harness.dart';

void main() {
  test('messages, receipts, replies, reactions and deletion', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]), b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final toB = b.engine.me, toA = a.engine.me;

    final id = await a.engine.sendText(toB, 'Hello Ben 👋');
    await until(() => b.texts(toA).isNotEmpty);
    expect(b.texts(toA), ['Hello Ben 👋']);
    expect(b.engine.chat(toA)!.unread, 1);
    await until(() => a.engine.message(id)!.status == Delivery.delivered);

    await b.engine.markRead(toA);
    expect(b.engine.chat(toA)!.unread, 0);
    await until(() => a.engine.message(id)!.status == Delivery.read);

    final re = await b.engine.sendText(toA, 'Hi', replyTo: id);
    await b.engine.react(id, '❤️');
    await until(
      () => a.engine.messages(toB).any((m) => m.reactions[toB] == '❤️'),
    );
    await until(() => a.engine.message(re) != null);
    expect(a.engine.message(re)!.replyTo, id);

    // Only the author can delete for everyone.
    await a.engine.deleteForEveryone(re);
    expect(a.engine.message(re)!.kind, 'text');
    await b.engine.deleteForEveryone(re);
    await until(() => a.engine.message(re)!.kind == 'deleted');
    expect(a.engine.message(re)!.body, '');
  });

  test('read receipts can be turned off', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await b.engine.setReadReceipts(false);
    final id = await a.engine.sendText(b.engine.me, 'x');
    await until(() => b.texts(a.engine.me).isNotEmpty);
    await b.engine.markRead(a.engine.me);
    final id2 = await a.engine.sendText(b.engine.me, 'y');
    await until(() => a.engine.message(id2)!.status == Delivery.delivered);
    expect(a.engine.message(id)!.status, Delivery.delivered);
  });

  test('the phones are never online at the same time', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final toA = a.engine.me, toB = b.engine.me;
    await b.goOffline();
    final ids = [
      for (var i = 0; i < 5; i++) await a.engine.sendText(toB, 'm$i'),
    ];
    await until(() => a.engine.message(ids.last)!.status == Delivery.sent);
    await a.goOffline();

    b.comeOnline();
    await until(() => b.texts(toA).length == 5);
    expect(b.texts(toA), ['m0', 'm1', 'm2', 'm3', 'm4']);
    final reply = await b.engine.sendText(toA, 'back');
    await until(() => b.engine.message(reply)!.status == Delivery.sent);
    await b.goOffline();

    a.comeOnline();
    await until(() => a.texts(toB).contains('back'));
    await until(() => a.engine.message(ids.last)!.status == Delivery.delivered);
  });

  test('keeps working when one relay dies', () async {
    final r1 = await startRelay(), r2 = await startRelay(auth: false);
    final urls = [r1.url, r2.url];
    final a = Device('A', urls), b = Device('B', urls);
    await befriend(a, b);
    await a.engine.sendText(b.engine.me, 'both up');
    await until(() => b.texts(a.engine.me).length == 1);
    await r1.stop();
    await a.engine.sendText(b.engine.me, 'one down');
    await until(() => b.texts(a.engine.me).length == 2);
    expect(b.texts(a.engine.me), ['both up', 'one down']);
  });

  test('messages written without a connection go out later', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final path = a.engine.me;
    await a.goOffline();
    a.comeOnline();
    final id = await a.engine.sendText(b.engine.me, 'queued');
    expect(a.engine.message(id)!.status, Delivery.waiting);
    await until(() => b.texts(path).contains('queued'));
  });

  test('moving to another relay keeps the conversation', () async {
    final r1 = await startRelay(), r2 = await startRelay();
    final a = Device('A', [r1.url]), b = Device('B', [r1.url]);
    await befriend(a, b);
    await b.engine.setRelays([r2.url]);
    await until(
      () => a.engine.db
          .select('SELECT relays FROM contacts')
          .first['relays']
          .toString()
          .contains(r2.url),
    );
    await a.engine.sendText(b.engine.me, 'found you');
    await until(() => b.texts(a.engine.me).contains('found you'));
    expect(r2.dump(), isNotEmpty);
  });

  test('disappearing messages vanish on both phones', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    await a.engine.setTimer(b.engine.me, 2);
    await until(() => b.engine.chat(a.engine.me)!.timer == 2);
    await a.engine.sendText(b.engine.me, 'poof');
    await until(() => b.texts(a.engine.me).isNotEmpty);
    await until(() => a.texts(b.engine.me).isEmpty, reason: 'sender copy');
    // The recipient's clock only starts when they read it.
    expect(b.texts(a.engine.me), ['poof']);
    await b.engine.markRead(a.engine.me);
    await until(() => b.texts(a.engine.me).isEmpty, reason: 'recipient copy');
  });

  test('full storage stops a message, not the app', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final db = a.engine.db;
    final pages = db.select('PRAGMA page_count').first.values.first as int;
    db.execute('PRAGMA max_page_count = $pages');
    final long = 'x' * 8000;
    await expectLater(
      () async {
        for (var i = 0; i < 50; i++) {
          await a.engine.sendText(b.engine.me, long);
        }
      }(),
      throwsA(isA<SqliteException>().having((e) => e.resultCode, 'code', 13)),
    );

    db.execute('PRAGMA max_page_count = 1073741823');
    await a.engine.sendText(b.engine.me, 'room again');
    await until(() => b.texts(a.engine.me).contains('room again'));
  });
}
