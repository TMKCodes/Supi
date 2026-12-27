import 'dart:convert';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/invite.dart';
import 'package:burrow/core/mini_relay.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

void main() {
  late Device a, b;
  late MiniRelay relay;
  late String url;

  setUp(() async {
    relay = await startRelay();
    url = relay.url;
    a = Device('Aino', [url]);
    b = Device('Ben', [url]);
    await befriend(a, b);
  });

  Future<void> sees(Device d, String chat, String text) => until(
    () => d.texts(chat).contains(text),
    reason: '${d.name} sees "$text"',
  );

  test('three devices each, and everybody sees everything', () async {
    final toA = a.engine.me, toB = b.engine.me;
    await a.engine.sendText(toB, 'before');
    await sees(b, toA, 'before');
    final a2 = await linked(a, 'Computer'), a3 = await linked(a, 'Tablet');
    final b2 = await linked(b, 'Laptop');
    expect(a2.engine.me, toA);
    expect({a.engine.self, a2.engine.self, a3.engine.self}, hasLength(3));
    // The history came along.
    expect(a3.texts(toB), ['before']);
    await met([a, a2, a3, b, b2]);

    final all = [a, a2, a3, b, b2];
    for (final d in all) {
      final mine = d.engine.me == toA;
      final id = await d.engine.sendText(mine ? toB : toA, 'from ${d.name}');
      for (final o in all) {
        await sees(o, o.engine.me == toA ? toB : toA, 'from ${d.name}');
        expect(o.engine.message(id)!.sender, d.engine.me);
      }
    }
    // One chat and one contact, however many devices there are.
    for (final d in all) {
      expect(d.engine.chats, hasLength(1), reason: d.name);
      expect(d.engine.contacts, hasLength(1), reason: d.name);
    }
    expect(
      await a3.engine.safetyNumber(toB),
      await b2.engine.safetyNumber(toA),
    );
    expect(b.texts(toA).where((t) => t == 'from Tablet'), hasLength(1));
  });

  test('reading, reacting, deleting and settings reach the others', () async {
    final toA = a.engine.me, toB = b.engine.me;
    final a2 = await linked(a, 'Computer');
    await met([a, a2, b]);
    final id = await b.engine.sendText(toA, 'hello');
    await sees(a, toB, 'hello');
    await sees(a2, toB, 'hello');
    expect(a.engine.chat(toB)!.unread, 1);
    await a2.engine.markRead(toB);
    await until(() => a.engine.chat(toB)!.unread == 0, reason: 'read there');
    await until(() => b.engine.message(id)!.status == Delivery.read);

    await a2.engine.react(id, '👍');
    for (final d in [a, b]) {
      await until(
        () => d.engine
            .messages(d == a ? toB : toA)
            .any((m) => m.reactions[toA] == '👍'),
        reason: '${d.name} sees the reaction',
      );
    }
    final mine = await a2.engine.sendText(toB, 'oops');
    await sees(a, toB, 'oops');
    // The one that sent it hears about it, and tells the other.
    await until(() => a.engine.message(mine)!.status == Delivery.delivered);
    await b.engine.markRead(toA);
    for (final d in [a, a2]) {
      await until(() => d.engine.message(mine)!.status == Delivery.read);
    }
    // Written on one device and deleted on another.
    await a.engine.deleteForEveryone(mine);
    for (final d in [a2, b]) {
      await until(() => d.engine.message(mine)!.kind == 'deleted');
    }
    await a.engine.setTimer(toB, 3600);
    for (final d in [a2, b]) {
      await until(() => d.engine.chats.single.timer == 3600);
    }
    await a2.engine.setName('Aino B.');
    await until(() => a.engine.name == 'Aino B.');
    await until(() => b.engine.contact(toA)!.name == 'Aino B.');
    await a2.engine.setReadReceipts(false);
    await until(() => !a.engine.sendsReadReceipts);
    await a.engine.setVerified(toB, true);
    await until(() => a2.engine.contact(toB)!.verified);
  });

  test('a device works while the main one is off', () async {
    final toA = a.engine.me, toB = b.engine.me;
    final a2 = await linked(a, 'Computer');
    await met([a, a2, b]);
    await a.goOffline();
    await a2.engine.sendText(toB, 'phone is empty');
    await sees(b, toA, 'phone is empty');
    await b.engine.sendText(toA, 'fine');
    await sees(a2, toB, 'fine');
    a.comeOnline();
    await sees(a, toB, 'phone is empty');
    await sees(a, toB, 'fine');
  });

  test('new contacts reach every device, whoever adds them', () async {
    final a2 = await linked(a, 'Computer');
    await met([a, a2, b]);
    final c = Device('Caro', [url]), d = Device('Dev', [url]);
    // Someone scans the linked device.
    final code = Invite.parse(await a2.engine.createInvite());
    expect(code.account, a.engine.me);
    expect(code.id, a2.engine.self);
    expect(await c.engine.acceptInvite(code), a.engine.me);
    // And the linked device scans someone.
    await a2.engine.acceptInvite(Invite.parse(await d.engine.createInvite()));
    await met([a, a2, c]);
    await met([a, a2, d]);
    for (final x in [c, d]) {
      expect(x.engine.contacts.map((k) => k.id), [a.engine.me]);
      await a.engine.sendText(x.engine.me, 'hi ${x.name}');
      await sees(x, a.engine.me, 'hi ${x.name}');
      await sees(a2, x.engine.me, 'hi ${x.name}');
    }
    for (final x in [a, a2]) {
      expect(x.engine.contacts.map((k) => k.name), ['Ben', 'Caro', 'Dev']);
    }
    await a2.engine.removeContact(c.engine.me);
    await until(() => a.engine.contact(c.engine.me) == null);
    await expectLater(
      a.engine.acceptInvite(Invite.parse(await a2.engine.createInvite())),
      throwsFormatException,
    );
  });

  test('groups', () async {
    final c = Device('Caro', [url]);
    await befriend(b, c);
    final a2 = await linked(a, 'Computer');
    await met([a, a2, b]);
    final g = await b.engine.createGroup('Cabin', [a.engine.me, c.engine.me]);
    final all = [a, a2, b, c];
    await until(() => all.every((d) => d.engine.group(g) != null));
    for (final d in all) {
      await d.engine.sendText(g, 'from ${d.name}');
    }
    for (final d in all) {
      for (final o in all) {
        await sees(d, g, 'from ${o.name}');
      }
      expect(d.engine.group(g)!.members, hasLength(3));
    }
    expect(c.engine.contacts.map((x) => x.name), ['Ben']);

    // One made on the linked device can be changed on the main one.
    final h = await a2.engine.createGroup('Two', [b.engine.me]);
    await until(() => a.engine.group(h) != null && b.engine.group(h) != null);
    await a.engine.updateGroup(h, name: 'Three');
    for (final d in [a2, b]) {
      await until(() => d.engine.group(h)!.name == 'Three');
    }
    await a2.engine.leaveGroup(g);
    await until(() => a.engine.chat(g) == null);
    await until(() => c.engine.group(g)!.members.length == 2);
  });

  test('nothing is lost while others do not know the device yet', () async {
    final toA = a.engine.me, toB = b.engine.me;
    await b.goOffline();
    final a2 = await linked(a, 'Computer');
    await met([a, a2]);
    b.comeOnline();
    // Sent before the news could have arrived.
    await b.engine.sendText(toA, 'to the old one');
    await sees(a, toB, 'to the old one');
    await sees(a2, toB, 'to the old one');
    await met([a2, b]);
    expect(a2.texts(toB).where((t) => t == 'to the old one'), hasLength(1));
  });

  test('a locked main device passes on what others send', () async {
    final toA = a.engine.me, toB = b.engine.me;
    final a2 = await linked(a, 'Computer');
    await met([a, a2, b]);
    await a.engine.setPassphrase('correct horse');
    // Like an older version, that knows nothing of devices.
    final db = b.engine.db;
    db.execute('DELETE FROM lists');
    db.execute('DELETE FROM contacts WHERE id = ?', [a2.engine.self]);
    a.engine.lock();
    await b.engine.sendText(toA, 'only to the phone');
    await sees(a2, toB, 'only to the phone');
    expect(a.engine.safe.locked, isTrue);
  });

  test('contacts who update later meet the new device after all', () async {
    final c = Device('Cleo', [url]);
    await befriend(a, c);
    final toA = a.engine.me;
    await b.goOffline();
    await c.goOffline();
    final a2 = await linked(a, 'Computer');
    await met([a, a2]);
    await until(
      () => a2.engine.db.select('SELECT 1 FROM outbox WHERE contact = ?', [
        toA,
      ]).isEmpty,
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // An older version confirms what it does not know, and drops it.
    for (final d in [b, c]) {
      a.engine.db.execute('DELETE FROM outbox WHERE contact = ?', [
        d.engine.me,
      ]);
    }
    relay.forget();
    // One says so by itself after its update.
    final db = openEncrypted(b.path, b.key);
    db.execute("DELETE FROM kv WHERE k = 'here'");
    db.close();
    b.comeOnline();
    await met([a, a2, b]);
    await a2.engine.sendText(b.engine.me, 'from the computer');
    await sees(b, toA, 'from the computer');
    // The other one is found out when it confirms a message.
    c.comeOnline();
    await a.engine.sendText(c.engine.me, 'hi');
    await met([a, a2, c]);
    await a2.engine.sendText(c.engine.me, 'from the computer');
    await sees(c, toA, 'from the computer');
  });

  test('a removed device is out, and erases itself', () async {
    final toA = a.engine.me, toB = b.engine.me;
    final a2 = await linked(a, 'Computer'), a3 = await linked(a, 'Tablet');
    await met([a, a2, a3, b]);
    await expectLater(a2.engine.removeDevice(a3.engine.self), throwsStateError);
    expect(a.engine.canLink, isFalse);
    await expectLater(linked(a, 'Fourth'), throwsStateError);
    var told = false;
    a2.engine.onUnlinked = () => told = true;
    final gone = a2.engine.self;
    await a.engine.removeDevice(gone);
    await until(() => told, reason: 'it hears of it');
    await until(() => !b.engine.devicesOf(toA).contains(gone));
    await until(() => !a3.engine.devicesOf(toA).contains(gone));
    expect(a.engine.ownDevices.map((d) => d.name), ['Phone', 'Tablet']);
    // Even if it goes on, nobody listens.
    a2.engine.db.execute("DELETE FROM kv WHERE k = 'unlinked'");
    await a2.engine.sendText(toB, 'still here');
    await b.engine.sendText(toA, 'secret');
    await sees(a, toB, 'secret');
    await sees(a3, toB, 'secret');
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(a2.texts(toB), isNot(contains('secret')));
    for (final d in [a, a3, b]) {
      expect(d.texts(d == b ? toA : toB), isNot(contains('still here')));
    }
    // There is room again. A device can also leave by itself.
    final a4 = await linked(a, 'Fourth');
    await met([a, a3, a4, b]);
    await a4.engine.sayGoodbye();
    await until(() => a.engine.ownDevices.length == 2);
  });

  test('lists cannot be forged', () async {
    final a2 = await linked(a, 'Computer');
    await met([a, a2, b]);
    final list = a.engine.db.select('SELECT list FROM lists').single['list'];
    final j = jsonDecode(list as String) as Map<String, dynamic>;
    final good = DeviceList.fromJson(j);
    final key = await SqlSignalStore(a.engine.db).getIdentityKeyPair();
    // Ben's device, which never agreed to belong to Aino.
    final stolen = DeviceList.sign(key, 9, {
      ...good.devices,
      b.engine.self: (since: 9, consent: good.devices.values.last.consent),
    });
    expect(() => DeviceList.fromJson(stolen.toJson()), throwsFormatException);
    // Signed by somebody else.
    final other = await SqlSignalStore(b.engine.db).getIdentityKeyPair();
    final forged = DeviceList.sign(other, 9, good.devices);
    expect(
      () => DeviceList.fromJson({'l': stolen.text, 's': forged.sig}),
      throwsFormatException,
    );
    expect(
      () => DeviceList.fromJson({
        'l': good.text.replaceFirst('",1,', '",7,'),
        's': good.sig,
      }),
      throwsFormatException,
    );
    // The copy holds nothing of the main device's own keys.
    final secret = a.engine.db.get('identity')!;
    final all = [
      for (final r in a2.engine.db.select('SELECT v FROM kv')) r['v'],
    ];
    expect(all, isNot(contains(secret)));
  });
}
