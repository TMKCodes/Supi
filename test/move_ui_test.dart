import 'package:burrow/core/move.dart';
import 'package:burrow/core/safe.dart';
import 'package:burrow/lock.dart';
import 'package:burrow/ui/move.dart';
import 'package:burrow/ui/settings.dart';
import 'package:burrow/ui/welcome.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';
import 'links_test.dart' show FakeWire;
import 'move_test.dart' show New, Old;
import 'ui_test.dart' show go, loadFonts, settle, shoot, show;

void main() {
  setUpAll(loadFonts);

  testWidgets('moving through the interface', (t) async {
    late Device a;
    late String relay;
    final arrived = New();
    await go(t, () async {
      relay = (await startRelay()).url;
      a = Device('Aino', [relay]);
    });

    var arrives = false;
    await show(
      t,
      null,
      WelcomePage(onCreate: (_) {}, onArrive: () => arrives = true),
    );
    await shoot(t, '40-welcome');
    await t.tap(find.text('I have Supi on another device'));
    expect(arrives, isTrue);

    // Asks for the passphrase before anything else.
    Safe.memory = 64;
    lock.supported = true;
    addTearDown(() {
      lock.supported = false;
      lock.attach(null);
    });
    await go(t, () => a.engine.setPassphrase('correct horse'));
    lock.attach(a.engine);
    String? given;
    await show(t, a.engine, SettingsPage(onLeave: (p) => given = p));
    await t.scrollUntilVisible(find.text('Move to another device'), 200);
    await t.tap(find.text('Move to another device'));
    await settle(t);
    await shoot(t, '41-leave');
    Future<void> enter(String p) async {
      await t.enterText(find.byType(TextField), p);
      await t.tap(find.text('Continue'));
      for (var i = 0; i < 20 && given == null; i++) {
        await settle(t);
        if (find.text('Checking…').evaluate().isEmpty) break;
      }
    }

    await enter('wrong horse');
    expect(find.text('That is not the passphrase.'), findsOneWidget);
    expect(given, isNull);
    await enter('correct horse');
    expect(given, 'correct horse');

    // The new device, and then the old one.
    late Mover from, to;
    await go(t, () async {
      to = Mover.arriving(arrived, [relay], (_) async => FakeWire('new'));
      from = Mover.leaving(Old(a, passphrase: given), [
        relay,
      ], (_) async => FakeWire('old'));
      await until(() => to.online && from.online);
    });
    await show(t, null, MovePage(to, onClose: () {}));
    expect(find.text('Scan this with the old device'), findsOneWidget);
    await shoot(t, '42-code');
    await show(t, a.engine, MovePage(from, onClose: () {}), dark: true);
    await t.enterText(find.byType(TextField), 'nonsense');
    await t.pump();
    await t.ensureVisible(find.text('Continue'));
    await t.tap(find.text('Continue'));
    await t.pump();
    expect(find.textContaining('not a code for moving'), findsOneWidget);
    await t.enterText(find.byType(TextField), to.code);
    await t.pump();
    await t.ensureVisible(find.text('Continue'));
    await t.tap(find.text('Continue'));
    await go(t, () => until(() => to.stage == MoveStage.compare));
    await settle(t);
    expect(find.text(to.digits!), findsOneWidget);
    await shoot(t, '43-compare');
    await t.tap(find.text('Yes, move everything'));
    await go(
      t,
      () => until(
        () => from.stage == MoveStage.done && to.stage == MoveStage.done,
        limit: const Duration(seconds: 15),
      ),
    );
    await settle(t);
    expect(find.text('You have moved'), findsOneWidget);
    await shoot(t, '44-moved');

    var erased = false;
    await show(
      t,
      null,
      MovedAwayPage(onErase: () => erased = true, onStay: () {}),
      text: 1.5,
    );
    await shoot(t, '45-moved-away');
    await t.tap(find.text('Erase this phone'));
    await settle(t);
    expect(erased, isFalse);
    await t.tap(find.text('Erase'));
    await settle(t);
    expect(erased, isTrue);

    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await arrived.engine!.close();
      // The connections stay a moment for the last words.
      await Future<void>.delayed(const Duration(seconds: 4));
    });
    arrived.dispose();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
