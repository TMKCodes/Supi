import 'dart:io';

import 'package:burrow/core/invite.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/store.dart';
import 'package:burrow/main.dart';
import 'package:burrow/platform.dart';
import 'package:burrow/ui/settings.dart';
import 'package:burrow/ui/welcome.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' show Database;

import 'harness.dart';
import 'ui_test.dart' show go, loadFonts, settle, shoot;

void main() {
  setUpAll(loadFonts);

  testWidgets('removing the account from the settings', (t) async {
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      system,
      (_) async => null,
    );
    final dir = Directory.systemTemp.createTempSync('burrow_remove');
    var key = randomBytes(32);
    final file = File('${dir.path}/db');
    Future<Database> open() async => openEncrypted(file.path, key);
    late Device b;
    await go(t, () async {
      final relay = (await startRelay()).url;
      session.relays = [relay];
      b = Device('Ben', [relay]);
      await session.load(open: open);
    });
    session.create('Aino');
    final a = session.engine!, old = a.me;
    await go(t, () async {
      await b.engine.acceptInvite(Invite.parse(await a.createInvite()));
      await until(() => a.contact(b.engine.me) != null);
    });
    t.view.physicalSize = const Size(780, 1688);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(const Root());
    await settle(t);
    expect(find.text('Ben'), findsOneWidget);

    await t.tap(find.byTooltip('Settings'));
    await settle(t);
    await t.scrollUntilVisible(find.text('Remove account'), 200);
    await settle(t);
    await shoot(t, '46-settings-end');
    await t.tap(find.text('Remove account'));
    await settle(t);
    await shoot(t, '47-remove');
    await t.tap(find.text('Cancel'));
    await settle(t);
    expect(session.engine, same(a), reason: 'nothing without a yes');

    // The same thing the button does, but with the files of this test, one of
    // which cannot be deleted at first.
    await go(
      t,
      () => session
          .erase(
            wipe: () async => throw const FileSystemException('in use'),
            open: () async => throw KeyMissing(),
          )
          .onError<FileSystemException>((_, _) {}),
    );
    await settle(t);
    expect(find.byType(SettingsPage), findsNothing);
    expect(find.byType(TroublePage), findsOneWidget);

    await go(
      t,
      () => session.erase(
        wipe: () async {
          file.deleteSync();
          key = randomBytes(32);
        },
        open: open,
      ),
    );
    await settle(t);
    expect(find.byType(WelcomePage), findsOneWidget);
    expect(find.text('Ben'), findsNothing);

    // Starting over makes somebody else.
    await t.enterText(find.byType(TextField), 'Aino');
    await t.pump();
    await t.tap(find.text('Start'));
    await settle(t);
    expect(session.engine!.me, isNot(old));
    expect(session.engine!.chats, isEmpty);

    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await session.stop();
      await b.goOffline();
    });
    dir.deleteSync(recursive: true);
  });

  testWidgets('the button asks first, then removes', (t) async {
    late Device a;
    await go(t, () async => a = Device('Aino', [(await startRelay()).url]));
    var removed = 0;
    await t.pumpWidget(
      BurrowApp(
        engine: a.engine,
        home: SettingsPage(onErase: () => removed++),
      ),
    );
    await settle(t);
    await t.scrollUntilVisible(find.text('Remove account'), 200);
    await t.tap(find.text('Remove account'));
    await settle(t);
    expect(removed, 0);
    await t.tap(find.text('Remove'));
    await settle(t);
    expect(removed, 1);
    await t.pumpWidget(const SizedBox());
    await go(t, a.goOffline);
  });
}
