import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/large.dart';
import 'package:burrow/core/media.dart';
import 'package:burrow/core/mini_relay.dart';
import 'package:burrow/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';
import 'large_test.dart' show noise, onDisk, pieces, ready, video, whole;

/// Two of these connect once each has what the other one made.
class FakeWire extends Wire {
  FakeWire(this.owner) {
    made.add(this);
  }

  static final made = <FakeWire>[];
  static int _n = 0;

  final String owner;
  late final name = 'wire ${_n++}';
  FakeWire? other;
  bool closed = false;

  /// Swallows everything without a word, like a network that went away.
  bool dead = false;
  final sent = <String>[];

  static FakeWire _named(String n) => made.firstWhere((w) => w.name == n);

  @override
  Future<String> offer() async => name;
  @override
  Future<String> answer(String offer) async {
    other = _named(offer);
    return name;
  }

  @override
  Future<void> accept(String answer) async {
    other = _named(answer);
    for (final w in [this, other!]) {
      Timer.run(() => w.onOpen?.call(true));
    }
  }

  @override
  Future<void> send(String text) async {
    if (closed || other == null) throw StateError('closed');
    sent.add(text);
    if (dead) return;
    Timer.run(() {
      if (!other!.closed) other!.onText?.call(text);
    });
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (!dead) Timer.run(() => other?.onOpen?.call(false));
  }
}

void allow(Device d) => d.engine.links.openWire = () async => FakeWire(d.name);

Future<(MiniRelay, Device, Device)> pair() async {
  final relay = await startRelay();
  final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
  await befriend(a, b);
  allow(a);
  allow(b);
  return (relay, a, b);
}

Future<void> connect(Device a, Device b) async {
  a.engine.links.reach(b.engine.me);
  await until(
    () =>
        a.engine.links.isOpen(b.engine.me) &&
        b.engine.links.isOpen(a.engine.me),
    reason: 'they connect',
  );
}

Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 250));

void main() {
  setUp(() {
    FakeWire.made.clear();
    Links.patience = const Duration(seconds: 4);
  });

  test('the first message sets up a connection and takes it', () async {
    final (relay, a, b) = await pair();
    await quiet();
    final id = await a.engine.sendText(b.engine.me, 'good morning');
    await until(() => a.engine.message(id)!.status == Delivery.delivered);
    expect(a.engine.links.isOpen(b.engine.me), isTrue);
    // From here on the relay notices nothing at all.
    await quiet();
    final before = relay.dump().length;
    for (var i = 0; i < 5; i++) {
      await a.engine.sendText(b.engine.me, 'a$i');
      await b.engine.sendText(a.engine.me, 'b$i');
    }
    await until(() => a.texts(b.engine.me).length == 11);
    await until(() => b.texts(a.engine.me).length == 11);
    await b.engine.markRead(a.engine.me);
    await until(() => a.engine.message(id)!.status == Delivery.read);
    await quiet();
    expect(relay.dump().length, before);
    expect(b.texts(a.engine.me).where((t) => t.startsWith('a')), [
      for (var i = 0; i < 5; i++) 'a$i',
    ]);
    // What goes over the wire is sealed too.
    expect(
      FakeWire.made.expand((w) => w.sent).join(),
      isNot(contains('morning')),
    );
  });

  test('both ask at the same moment', () async {
    final (_, a, b) = await pair();
    a.engine.links.reach(b.engine.me);
    b.engine.links.reach(a.engine.me);
    await connect(a, b);
    await quiet();
    expect(FakeWire.made.where((w) => !w.closed).length, 2);
    await a.engine.sendText(b.engine.me, 'x');
    await until(() => b.texts(a.engine.me).contains('x'));
  });

  test('messages do not get lost when the connection dies', () async {
    final (_, a, b) = await pair();
    await connect(a, b);
    final first = FakeWire.made.firstWhere((w) => w.owner == 'A');
    for (final w in FakeWire.made) {
      w.dead = true;
    }
    final id = await a.engine.sendText(b.engine.me, 'still here');
    await until(
      () => b.texts(a.engine.me).contains('still here'),
      limit: const Duration(seconds: 12),
    );
    expect(first.closed, isTrue);
    await until(
      () => a.engine.message(id)!.status == Delivery.delivered,
      limit: const Duration(seconds: 12),
    );
    expect(b.texts(a.engine.me), ['still here']);
  });

  test('someone offline holds up only the first message', () async {
    Links.patience = const Duration(milliseconds: 700);
    final (_, a, b) = await pair();
    await b.goOffline();
    final w = Stopwatch()..start();
    final id = await a.engine.sendText(b.engine.me, 'one');
    await until(() => a.engine.message(id)!.status == Delivery.sent);
    expect(w.elapsedMilliseconds, inInclusiveRange(600, 2500));
    b.comeOnline();
    await until(() => b.texts(a.engine.me).contains('one'));
  });

  test('switched off on either side, relays carry everything', () async {
    final (_, a, b) = await pair();
    await connect(a, b);
    await b.engine.setSendsDirectly(false);
    await until(() => !a.engine.links.isOpen(b.engine.me));
    final wires = FakeWire.made.length;
    for (final (x, y) in [(a, b), (b, a)]) {
      final id = await x.engine.sendText(y.engine.me, 'hi');
      await until(() => x.engine.message(id)!.status == Delivery.delivered);
    }
    // B never opens one, so its address stays unknown.
    expect(FakeWire.made.skip(wires).map((w) => w.owner), isNot(contains('B')));
    expect(a.engine.links.isOpen(b.engine.me), isFalse);
  });

  test('people known only from a group are not connected to', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    final c = Device('C', [relay.url]);
    await befriend(a, b);
    await befriend(a, c);
    final g = await a.engine.createGroup('Trip', [b.engine.me, c.engine.me]);
    await until(
      () =>
          b.engine.isQuantumSafe(c.engine.me) &&
          c.engine.isQuantumSafe(b.engine.me),
    );
    [a, b, c].forEach(allow);
    b.engine.links.reach(c.engine.me);
    await b.engine.sendText(g, 'all');
    await until(() => c.texts(g).contains('all'));
    await until(() => a.texts(g).contains('all'));
    expect(FakeWire.made, isEmpty);
  });

  test('photos, files and videos leave nothing on relays', () async {
    final (relay, a, b) = await pair();
    await connect(a, b);
    await quiet();
    final before = relay.dump().length;
    final small = noise(100000), big = noise(3000000);
    final one = await a.engine.sendMedia(
      b.engine.me,
      Media(kind: MediaKind.file, name: 'x.bin', size: small.length),
      small,
    );
    final two = await a.engine.sendLarge(b.engine.me, video(big), onDisk(big));
    await ready(b, one);
    await ready(b, two);
    expect(b.engine.mediaBytes(one), small);
    expect(await whole(b, two, big.length), big);
    await until(
      () => a.engine.db.select('SELECT 1 FROM direct').isEmpty,
      reason: 'A hears that it arrived',
    );
    await quiet();
    expect(relay.dump().length, before);
    expect(a.engine.progress(two), isNull);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'a transfer that breaks off goes on through relays',
    () async {
      final (_, a, b) = await pair();
      await connect(a, b);
      final big = noise(4000000);
      final id = await a.engine.sendLarge(b.engine.me, video(big), onDisk(big));
      await until(() => pieces(b) > 20, limit: const Duration(seconds: 20));
      final got = pieces(b);
      expect(got, lessThan(largeCount(big.length)));
      // No new connection either.
      a.engine.links.openWire = null;
      a.engine.links.closeAll();
      await ready(b, id);
      expect(await whole(b, id, big.length), big);
      await until(() => a.engine.db.select('SELECT 1 FROM direct').isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
    tags: 'slow',
  );

  test('nobody gets attachments that were not sent to them', () async {
    final (_, a, b) = await pair();
    final c = Device('C', a.relays);
    await befriend(a, c);
    allow(c);
    await connect(a, c);
    final d = noise(100000);
    final id = await a.engine.sendLarge(b.engine.me, video(d), onDisk(d));
    await ready(b, id);
    expect(await c.engine.links.fetch(a.engine.me, id, 0), isNull);
    expect(await c.engine.links.fetch(a.engine.me, 'nothing', 0), isNull);
    // Nonsense and forgeries do not break the connection.
    final w = FakeWire.made.lastWhere((w) => w.owner == 'C' && !w.closed);
    for (final t in [
      '',
      '[]',
      '{}',
      '["EVENT",1,{}]',
      '["GET","x"]',
      '["OK",99,true]',
      '["GOT",5]',
      jsonEncode(['EVENT', 3, 'x' * 500000]),
    ]) {
      await w.send(t);
    }
    await quiet();
    await c.engine.sendText(a.engine.me, 'fine');
    await until(() => a.texts(c.engine.me).contains('fine'));
    expect(a.engine.links.isOpen(c.engine.me), isTrue);
  });

  test('while locked, attachments wait and messages still arrive', () async {
    final (_, a, b) = await pair();
    await connect(a, b);
    await a.engine.setPassphrase('correct horse battery');
    final d = Uint8List.fromList(noise(60000));
    final id = await a.engine.sendLarge(b.engine.me, video(d), onDisk(d));
    await ready(b, id);
    a.engine.lock();
    expect(await b.engine.links.fetch(a.engine.me, id, 0), isNull);
    await b.engine.sendText(a.engine.me, 'psst');
    await until(
      () => a.engine.chat(b.engine.me)!.unread > 0,
      reason: 'it arrives',
    );
  });
}
