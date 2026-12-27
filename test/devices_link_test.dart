import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/media.dart';
import 'package:burrow/core/mini_relay.dart';
import 'package:burrow/core/move.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/safe.dart';
import 'package:flutter/material.dart' show Icons, Size, SizedBox;
import 'package:burrow/ui/move.dart';
import 'package:burrow/ui/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';
import 'large_test.dart' show noise;
import 'links_test.dart' show FakeWire, allow;
import 'move_test.dart' show New, Old;
import 'safe_test.dart' show FakeChip;
import 'ui_test.dart' show go, loadFonts, settle, shoot, show;

/// The main device of a test.
class Main implements Lending {
  Main(this.d, [this.passphrase]);
  final Device d;
  final String? passphrase;
  String? id;
  bool failsLater = false;

  File get copy => File('${d.dir.path}/copy');

  @override
  String get account => d.engine.me;

  @override
  Future<Cargo> pack(Json application) async {
    final key = passphrase == null ? null : d.engine.safe.takeAlong();
    final (i, k) = await d.engine.admitDevice(
      application,
      thisName: 'Phone',
      copy: copy,
      databaseKey: d.key,
    );
    id = i;
    return Cargo(copy, k, passphrase: passphrase, safeKey: key);
  }

  @override
  Future<void> confirm() => d.engine.confirmDevice(id!);
  @override
  Future<void> takeBack() => d.engine.removeDevice(id!);
}

class Broken extends New {
  @override
  Future<void> install(Cargo c) async =>
      throw const FileSystemException('full');
}

void main() {
  late MiniRelay relay;
  late Device a, b;

  setUpAll(loadFonts);

  setUp(() async {
    Safe.memory = 64;
    Mover.linkLimit = const Duration(seconds: 5);
    Mover.lastLimit = const Duration(seconds: 3);
    FakeWire.made.clear();
  });

  Future<void> begin() async {
    relay = await startRelay();
    a = Device('Aino', [relay.url]);
    b = Device('Ben', [relay.url]);
    await befriend(a, b);
  }

  New fresh([New? n]) {
    final x = n ?? New();
    addTearDown(() async {
      await x.engine?.close();
      Safe.chip = null;
      x.dispose();
    });
    return x;
  }

  Mover from(Main m) =>
      Mover.linking(m, [relay.url], (_) async => FakeWire('old'));
  Mover to(New n, {bool? link}) =>
      Mover.arriving(n, [relay.url], (_) async => FakeWire('new'), link: link);

  Future<void> agree(Mover x, Mover y) async {
    await until(
      () => x.stage == MoveStage.compare && y.stage == MoveStage.compare,
      reason: '${x.stage} ${x.problem}, ${y.stage} ${y.problem}',
    );
    expect(x.digits, y.digits);
    x.confirm(true);
  }

  Future<void> ended(Mover m, MoveStage s) => until(
    () => m.stage == s,
    reason: 'becomes $s, not ${m.stage} ${m.problem}',
    limit: const Duration(seconds: 15),
  );

  test('a device is linked, and both go on', () async {
    await begin();
    await a.engine.sendText(b.engine.me, 'before');
    final m = Main(a), n = fresh();
    final x = from(m), y = to(n, link: true);
    x.use(y.code);
    await agree(x, y);
    await ended(x, MoveStage.done);
    await ended(y, MoveStage.done);
    expect(y.links, isTrue);
    expect(a.closed, isFalse);
    expect(m.copy.existsSync(), isFalse);
    final e = n.engine!;
    expect(e.me, a.engine.me);
    expect(e.self, isNot(a.engine.self));
    expect(e.isMain, isFalse);
    expect(e.ownDevices.map((d) => d.name), ['Phone', 'Computer']);
    expect(a.engine.ownDevices.map((d) => d.name), ['Phone', 'Computer']);
    expect(e.messages(b.engine.me).map((m) => m.body), contains('before'));
    await until(() => b.engine.devicesOf(a.engine.me).length == 2);
    await b.engine.sendText(a.engine.me, 'to both');
    await until(
      () => e.messages(b.engine.me).any((m) => m.body == 'to both'),
      reason: 'the new one receives',
    );
    await until(() => a.texts(b.engine.me).contains('to both'));
    await e.sendText(b.engine.me, 'from the new one');
    await until(() => b.texts(a.engine.me).contains('from the new one'));
    await until(() => a.texts(b.engine.me).contains('from the new one'));
  });

  test('with a passphrase, and while the main device is locked', () async {
    await begin();
    final oldChip = FakeChip(), newChip = FakeChip();
    Safe.chip = oldChip;
    await a.engine.setPassphrase('correct horse');
    await a.engine.sendText(b.engine.me, 'secret');
    final n = fresh();
    final x = from(Main(a, 'correct horse')), y = to(n);
    y.use(x.code);
    await agree(x, y);
    Safe.chip = newChip;
    await ended(y, MoveStage.done);
    await ended(x, MoveStage.done);
    final e = n.engine!;
    expect(e.safe.locked, isTrue);
    expect(newChip.keys, hasLength(1));
    // Both are locked, and it still arrives.
    a.engine.lock();
    await b.engine.sendText(a.engine.me, 'while locked');
    await until(
      () => e.chat(b.engine.me)!.unread > 0,
      reason: 'it arrives locked',
    );
    expect(await e.unlock('wrong horse'), isFalse);
    expect(await e.unlock('correct horse'), isTrue);
    final texts = e.messages(b.engine.me).map((m) => m.body);
    expect(texts, containsAll(['secret', 'while locked']));
    // Changing it on one device leaves the other one alone.
    Safe.chip = oldChip;
    expect(await a.engine.unlock('correct horse'), isTrue);
  });

  test('when it fails, the device goes off the list again', () async {
    await begin();
    final m = Main(a), x = from(m), y = to(fresh(Broken()));
    x.use(y.code);
    await agree(x, y);
    await ended(y, MoveStage.failed);
    await ended(x, MoveStage.failed);
    await until(() => a.engine.ownDevices.length == 1);
    await until(() => !m.copy.existsSync());
    expect(a.engine.canLink, isTrue);
    await a.engine.sendText(b.engine.me, 'as before');
    await until(() => b.texts(a.engine.me).contains('as before'));
  });

  test('linking on one and moving on the other changes nothing', () async {
    await begin();
    for (final link in [true, false]) {
      final n = fresh(), y = to(n, link: link);
      final x = link
          ? Mover.leaving(Old(a), [relay.url], (_) async => FakeWire('old'))
          : from(Main(a));
      x.use(y.code);
      await ended(x, MoveStage.failed);
      await ended(y, MoveStage.failed);
      expect(x.problem, contains('Choose the same on both'));
      expect(y.problem, contains('Choose the same on both'));
      expect(n.engine, isNull);
      expect(a.closed, isFalse);
      expect(a.engine.ownDevices, hasLength(1));
    }
    await a.engine.sendText(b.engine.me, 'as before');
    await until(() => b.texts(a.engine.me).contains('as before'));
  });

  test('attachments reach every device, over relays and directly', () async {
    await begin();
    final a2 = await linked(a, 'Computer'), b2 = await linked(b, 'Laptop');
    final all = [a, a2, b, b2];
    await met(all);
    Future<void> goes(Uint8List data, String name) async {
      final media = Media(kind: MediaKind.file, size: data.length, name: name);
      final chat = b.engine.me;
      final id = media.isLarge
          ? await a2.engine.sendLarge(chat, media, Stream.value(data))
          : await a2.engine.sendMedia(chat, media, data);
      for (final d in all) {
        await until(
          () => d.engine.message(id)?.media?.state == MediaState.ready,
          reason: '${d.name} has $name',
          limit: const Duration(seconds: 25),
        );
        media.isLarge
            ? expect(
                (await d.engine.readLarge(id, 0, 1000)),
                data.sublist(0, 1000),
              )
            : expect(d.engine.mediaBytes(id), data);
      }
      await until(
        () => a2.engine.db.select('SELECT 1 FROM direct').isEmpty,
        reason: 'nothing is left to hand out',
        limit: const Duration(seconds: 25),
      );
    }

    await goes(randomBytes(40000), 'small');
    await goes(noise(maxMediaBytes + 100000), 'large');
    all.forEach(allow);
    await goes(randomBytes(40000), 'small, directly');
    expect(a2.engine.links.reaches(b.engine.me), isTrue);
    await goes(noise(maxMediaBytes + 100000), 'large, directly');
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('the pages', (t) async {
    late Device c;
    await go(t, () async {
      await begin();
      c = await linked(a, 'Windows computer');
    });
    String? given = 'none';
    await show(
      t,
      a.engine,
      SettingsPage(onLeave: (_) {}, onLink: (p) => given = p, onErase: () {}),
    );
    await t.scrollUntilVisible(find.text('Remove account'), 200);
    await shoot(t, '50-settings');
    await t.tap(find.text('Remove account'));
    await settle(t);
    expect(find.textContaining('This is your main device'), findsOneWidget);
    await shoot(t, '51-remove-main');
    await t.tap(find.text('Cancel'));
    await settle(t);
    await t.tap(find.text('Linked devices'));
    await settle(t);
    expect(find.text('This device, main'), findsOneWidget);
    await shoot(t, '52-devices');
    await t.tap(find.text('Link a device'));
    await settle(t);
    await shoot(t, '53-link');
    await t.tap(find.text('Continue'));
    expect(given, isNull);

    final n = fresh();
    final y = await t.runAsync(() async => to(n, link: true));
    await show(t, null, MovePage(y!, onClose: () {}));
    expect(find.textContaining('“Link a device”'), findsOneWidget);
    await shoot(t, '58-link-code');
    final x = await t.runAsync(() async => from(Main(a)));
    await show(t, a.engine, MovePage(x!, onClose: () {}));
    x.use(y.code);
    await go(t, () => until(() => x.stage == MoveStage.compare));
    await settle(t);
    expect(find.text('Yes, link it'), findsOneWidget);
    await shoot(t, '54-compare');
    await t.tap(find.text('Yes, link it'));
    await go(t, () => ended(x, MoveStage.done));
    await settle(t);
    expect(find.text('Linked'), findsOneWidget);
    await shoot(t, '55-linked');

    await show(t, a.engine, DevicesPage((_) {}), dark: true, text: 1.5);
    expect(find.text('Remove a device to link another one.'), findsOneWidget);
    await shoot(t, '56-devices-full');
    await t.tap(find.byTooltip('Remove Windows computer'));
    await settle(t);
    await shoot(t, '57-remove-device');
    await t.tap(find.text('Remove'));
    await go(t, () => until(() => a.engine.ownDevices.length == 2));
    await settle(t);
    expect(find.text('Windows computer'), findsNothing);
    await show(t, c.engine, DevicesPage((_) {}));
    expect(find.byIcon(Icons.close), findsNothing);
    expect(find.text('Link a device'), findsNothing);
    expect(t.view.physicalSize, isNot(Size.zero));
    // No timer may be left when the test ends.
    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await n.engine!.close();
      n.engine = null;
      for (final d in [a, b, c]) {
        await d.goOffline();
      }
    });
  }, timeout: const Timeout(Duration(minutes: 2)));
}
