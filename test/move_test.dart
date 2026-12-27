import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/mini_relay.dart';
import 'package:burrow/core/move.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/safe.dart';
import 'package:burrow/core/store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';
import 'links_test.dart' show FakeWire;
import 'safe_test.dart' show FakeChip;

class Old implements Leaving {
  Old(this.d, {this.passphrase});
  final Device d;
  final String? passphrase;
  bool erased = false;

  @override
  Future<Cargo> pack() async {
    final key = passphrase == null ? null : d.engine.safe.takeAlong();
    await d.goOffline();
    return Cargo(
      File(d.path),
      Uint8List.fromList(d.key),
      passphrase: passphrase,
      safeKey: key,
    );
  }

  bool get moved {
    final db = openEncrypted(d.path, d.key);
    final r = db.get('moved') != null;
    db.close();
    return r;
  }

  @override
  Future<void> resume() async {
    if (!moved) d.comeOnline();
  }

  @override
  Future<void> retire() async {
    final db = openEncrypted(d.path, d.key);
    db.put('moved', '1');
    db.close();
    await onRetired?.call();
  }

  Future<void> Function()? onRetired;

  @override
  Future<void> erase() async {
    File(d.path).deleteSync();
    erased = true;
  }
}

class New implements Arriving {
  final dir = Directory.systemTemp.createTempSync('burrow_new');
  Engine? engine;
  Future<void>? hold;

  @override
  String get name => 'Computer';

  @override
  Future<File> stage() async {
    // The real one asks the system for the folder.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    return File('${dir.path}/new');
  }

  @override
  Future<void> install(Cargo c) async {
    await hold;
    final f = c.file.renameSync('${dir.path}/db');
    engine = Engine.load(openEncrypted(f.path, c.key))!..start();
  }

  void dispose() => dir.deleteSync(recursive: true);
}

void main() {
  late MiniRelay relay;
  late Device a, b;
  late New arrived;

  setUp(() async {
    Safe.memory = 64;
    Mover.linkLimit = const Duration(seconds: 5);
    Mover.lastLimit = const Duration(seconds: 3);
    FakeWire.made.clear();
    relay = await startRelay();
    a = Device('Aino', [relay.url]);
    b = Device('Björn', [relay.url]);
    await befriend(a, b);
    arrived = New();
    addTearDown(() async {
      await arrived.engine?.close();
      Safe.chip = null;
      arrived.dispose();
    });
  });

  Mover leave(Old o) =>
      Mover.leaving(o, [relay.url], (_) async => FakeWire('old'));
  Mover arrive() =>
      Mover.arriving(arrived, [relay.url], (_) async => FakeWire('new'));

  Future<void> meet(Mover x, Mover y) async {
    await until(
      () => x.stage == MoveStage.compare && y.stage == MoveStage.compare,
      reason: 'they meet: ${x.stage} ${x.problem}, ${y.stage} ${y.problem}',
    );
    expect(x.digits, y.digits);
    expect(x.digits, matches(RegExp(r'^\d{3} \d{3}$')));
  }

  Future<void> ended(Mover m, MoveStage s) => until(
    () => m.stage == s,
    reason: '${m.leaves ? 'old' : 'new'} becomes $s, not ${m.stage}',
    limit: const Duration(seconds: 12),
  );

  Future<void> talks(Engine me, String text) async {
    await b.engine.sendText(me.me, 'to $text');
    await until(
      () => me.messages(b.engine.me).any((m) => m.body == 'to $text'),
      reason: 'the new device receives',
    );
    await me.sendText(b.engine.me, 'from $text');
    await until(
      () => b.engine.messages(me.me).any((m) => m.body == 'from $text'),
      reason: 'the new device sends',
    );
  }

  test('an account moves, and the chat goes on', () async {
    await a.engine.sendText(b.engine.me, 'before');
    await until(() => b.texts(a.engine.me).contains('before'));
    final me = a.engine.me, old = Old(a);
    final from = leave(old), to = arrive();
    from.use(to.code);
    await meet(from, to);
    expect(a.closed, isFalse, reason: 'nothing happens before the yes');
    from.confirm(true);
    await ended(from, MoveStage.done);
    await ended(to, MoveStage.done);
    expect(old.erased, isTrue);
    expect(arrived.engine!.me, me);
    expect(
      arrived.engine!.messages(b.engine.me).map((m) => m.body),
      contains('before'),
    );
    await talks(arrived.engine!, 'after');
  });

  test('the old device can show the code, and mail waits meanwhile', () async {
    final old = Old(a), me = a.engine.me;
    final from = leave(old), to = arrive();
    to.use(from.code);
    await meet(from, to);
    from.confirm(true);
    await until(() => a.closed);
    await b.engine.sendText(me, 'on the way');
    await ended(to, MoveStage.done);
    await until(
      () => arrived.engine!
          .messages(b.engine.me)
          .any((m) => m.body == 'on the way'),
      reason: 'it reaches the new device',
    );
  });

  test(
    'a passphrase comes along and gets the chip of the new device',
    () async {
      final oldChip = FakeChip(), newChip = FakeChip();
      Safe.chip = oldChip;
      await a.engine.setPassphrase('correct horse');
      await a.engine.sendText(b.engine.me, 'secret');
      final from = leave(Old(a, passphrase: 'correct horse')), to = arrive();
      from.use(to.code);
      await meet(from, to);
      Safe.chip = newChip;
      from.confirm(true);
      await ended(to, MoveStage.done);
      final e = arrived.engine!;
      expect(newChip.keys, hasLength(1));
      expect(e.db.get('safe.key'), isNull);
      expect(e.safe.locked, isTrue);
      expect(await e.unlock('wrong horse'), isFalse);
      expect(await e.unlock('correct horse'), isTrue);
      expect(e.messages(b.engine.me).map((m) => m.body), contains('secret'));
    },
  );

  test('a different number stops it, and nothing changes', () async {
    final from = leave(Old(a)), to = arrive();
    from.use(to.code);
    await meet(from, to);
    from.confirm(false);
    await ended(from, MoveStage.failed);
    await ended(to, MoveStage.failed);
    expect(a.closed, isFalse);
    expect(arrived.engine, isNull);
    await talks(a.engine, 'still here');
  });

  test(
    'a connection that ends halfway leaves the old device as it was',
    () async {
      // Long enough to be cut in the middle.
      a.engine.db.execute('CREATE TABLE big(x BLOB)');
      a.engine.db.execute('INSERT INTO big VALUES(?)', [randomBytes(3000000)]);
      final from = leave(Old(a)), to = arrive();
      from.use(to.code);
      await meet(from, to);
      from.confirm(true);
      await until(() => to.progress > 0.1);
      for (final w in FakeWire.made.toList()) {
        await w.close();
      }
      await ended(from, MoveStage.failed);
      await ended(to, MoveStage.failed);
      await until(() => !a.closed, reason: 'the old device goes on');
      expect((await arrived.stage()).existsSync(), isFalse);
      a.engine.db.execute('DROP TABLE big');
      await talks(a.engine, 'still here');
    },
  );

  test('cancelling on the new device brings the old one back', () async {
    a.engine.db.execute('CREATE TABLE big(x BLOB)');
    a.engine.db.execute('INSERT INTO big VALUES(?)', [randomBytes(3000000)]);
    final from = leave(Old(a)), to = arrive();
    from.use(to.code);
    await meet(from, to);
    from.confirm(true);
    await until(() => to.progress > 0.1);
    await to.cancel();
    await ended(from, MoveStage.failed);
    await until(() => !a.closed);
    expect(from.problem, contains('cancelled'));
  });

  test(
    'the end gets through over the relay when the connection is gone',
    () async {
      final old = Old(a);
      final from = leave(old), to = arrive();
      from.use(to.code);
      await meet(from, to);
      from.confirm(true);
      // Says nothing any more from the moment everything has arrived.
      await until(() => to.stage == MoveStage.finishing);
      for (final w in FakeWire.made) {
        w.dead = true;
      }
      await ended(from, MoveStage.done);
      await ended(to, MoveStage.done);
      expect(old.erased, isTrue);
    },
  );

  test(
    'without any answer the user decides, and never loses the account',
    () async {
      final old = Old(a);
      final from = leave(old), to = arrive();
      // Just before it would say so.
      old.onRetired = () async {
        for (final w in FakeWire.made) {
          w.dead = true;
        }
        await relay.stop();
      };
      from.use(to.code);
      await meet(from, to);
      from.confirm(true);
      await ended(to, MoveStage.unsure);
      expect(arrived.engine, isNull, reason: 'it does not take over by itself');
      expect(old.erased, isFalse);
      expect(File(a.path).existsSync(), isTrue);
      await to.takeOver();
      await ended(to, MoveStage.done);
      expect(arrived.engine!.me, isNotEmpty);
    },
  );

  test('an answer that comes late does not erase what the user kept', () async {
    final old = Old(a), stuck = Completer<void>();
    final from = leave(old), to = arrive();
    arrived.hold = stuck.future;
    from.use(to.code);
    await meet(from, to);
    from.confirm(true);
    await ended(from, MoveStage.unsure);
    expect(old.moved, isTrue, reason: 'it does not start by itself either');
    await from.cancel();
    stuck.complete();
    await ended(to, MoveStage.done);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(old.erased, isFalse);
    expect(File(a.path).existsSync(), isTrue);
  });

  test('strangers and wrong codes get nowhere', () async {
    final from = leave(Old(a)), to = arrive();
    final other = arrive();
    for (final wrong in ['hello', 'supi:abc', to.code.substring(0, 60)]) {
      expect(() => from.use(wrong), throwsFormatException);
    }
    expect(() => from.use(from.code), throwsFormatException);
    // Two new devices.
    expect(() => other.use(to.code), throwsFormatException);
    // Knows where to write, but not the secret.
    final forged = to.code.split('');
    forged[75] = forged[75] == 'A' ? 'B' : 'A';
    final stranger = leave(Old(a))..use(forged.join());
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(to.stage, MoveStage.code);
    from.use(to.code);
    await meet(from, to);
    await stranger.cancel();
    await other.cancel();
    await from.cancel();
  });
}
