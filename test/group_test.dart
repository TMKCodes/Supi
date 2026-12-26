import 'package:burrow/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

void main() {
  test('members who never met can talk, and removal is immediate', () async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]);
    final b = Device('Ben', [relay.url]);
    final c = Device('Caro', [relay.url]);
    final d = Device('Dev', [relay.url]);
    for (final x in [b, c, d]) {
      await befriend(a, x);
    }
    final g = await a.engine.createGroup('Cabin', [b.engine.me, c.engine.me]);
    await until(
      () => b.engine.group(g) != null && c.engine.group(g) != null,
      reason: 'invited',
    );

    // Sent at once, before Ben and Caro have been introduced to each other.
    final id = await b.engine.sendText(g, 'hi all');
    await until(() => c.texts(g).contains('hi all'), reason: 'introduced');
    await until(() => a.texts(g).contains('hi all'));
    await until(() => b.engine.message(id)!.status == Delivery.delivered);
    await a.engine.markRead(g);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(b.engine.message(id)!.status, Delivery.delivered);
    await c.engine.markRead(g);
    await until(() => b.engine.message(id)!.status == Delivery.read);

    // Strangers from a group do not land in the contact list.
    expect(c.engine.contacts.map((x) => x.name), ['Aino']);
    expect(c.engine.chats.length, 2);

    await a.engine.updateGroup(g, add: [d.engine.me], name: 'Cabin 2027');
    await until(() => d.engine.group(g) != null);
    await d.engine.sendText(g, 'thanks');
    for (final x in [a, b, c]) {
      await until(() => x.texts(g).contains('thanks'), reason: x.name);
    }
    expect(c.engine.group(g)!.name, 'Cabin 2027');

    await a.engine.updateGroup(g, remove: [b.engine.me]);
    await until(() => !b.engine.group(g)!.active);
    await until(() => !c.engine.group(g)!.members.containsKey(b.engine.me));
    await c.engine.sendText(g, 'without Ben');
    await until(() => d.texts(g).contains('without Ben'));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(b.texts(g), isNot(contains('without Ben')));
    await expectLater(b.engine.sendText(g, 'let me in'), throwsStateError);

    await d.engine.leaveGroup(g);
    await until(
      () =>
          a.engine.group(g)!.members.length == 2 &&
          c.engine.group(g)!.members.length == 2,
    );
    expect(d.engine.chat(g), isNull);
  });

  test('only the admin can change a group', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final g = await a.engine.createGroup('G', [b.engine.me]);
    await until(() => b.engine.group(g) != null);
    await expectLater(b.engine.updateGroup(g, name: 'X'), throwsStateError);
    await expectLater(b.engine.setTimer(g, 60), throwsStateError);
    // Ben's app has been modified and sends the change anyway.
    b.engine.db.execute('UPDATE groups SET admin = ?, name = ?', [
      b.engine.me,
      'Hijacked',
    ]);
    await b.engine.updateGroup(g, name: 'Hijacked too');
    await b.engine.setTimer(g, 60);
    await b.engine.sendText(g, 'marker');
    await until(() => a.texts(g).contains('marker'));
    expect(a.engine.group(g)!.name, 'G');
    expect(a.engine.group(g)!.admin, a.engine.me);
    expect(a.engine.chat(g)!.timer, 0);
  });
}
