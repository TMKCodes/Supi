import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:burrow/call.dart';
import 'package:burrow/core/engine.dart';
import 'package:burrow/core/invite.dart';
import 'package:burrow/core/media.dart';
import 'package:burrow/core/mini_relay.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/safe.dart';
import 'package:burrow/core/store.dart';
import 'package:burrow/lock.dart';
import 'package:burrow/main.dart';
import 'package:burrow/notify.dart';
import 'package:burrow/platform.dart';
import 'package:burrow/ui/chat.dart';
import 'package:burrow/ui/common.dart';
import 'package:burrow/ui/emoji.dart';
import 'package:burrow/ui/emoji_data.dart';
import 'package:burrow/ui/home.dart';
import 'package:burrow/ui/media.dart';
import 'package:burrow/ui/people.dart';
import 'package:burrow/ui/settings.dart';
import 'package:burrow/ui/welcome.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:sqlite3/sqlite3.dart' show Database;

import 'fake_line.dart';
import 'harness.dart';

/// Set SHOTS to a folder to save a picture of every screen.
final shots = Platform.environment['SHOTS'];

Future<void> shoot(WidgetTester t, String name) async {
  expect(t.takeException(), isNull, reason: name);
  if (shots == null) return;
  final image = await captureImage(find.byType(MaterialApp).evaluate().single);
  await t.runAsync(() async {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    File('$shots/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
  });
}

Future<void> show(
  WidgetTester t,
  Engine? engine,
  Widget page, {
  bool dark = false,
  double text = 1,
}) async {
  t.view.physicalSize = const Size(780, 1688);
  t.view.devicePixelRatio = 2;
  t.platformDispatcher.platformBrightnessTestValue = dark
      ? Brightness.dark
      : Brightness.light;
  t.platformDispatcher.textScaleFactorTestValue = text;
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearAllTestValues);
  await t.pumpWidget(BurrowApp(key: UniqueKey(), engine: engine, home: page));
  await settle(t);
}

/// Lets real sockets and isolates run, then draws the result.
Future<void> settle(WidgetTester t) async {
  for (var i = 0; i < 4; i++) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 60)),
    );
    await t.pump(const Duration(milliseconds: 300));
  }
}

/// Runs engine work to completion while frames keep coming, because work that
/// the interface started only advances when the test pumps.
Future<void> go(WidgetTester t, Future<void> Function() work) async {
  var done = false;
  Object? error;
  await t.runAsync(() async {
    unawaited(
      work().then((_) => done = true, onError: (Object e) => error = e),
    );
  });
  final end = DateTime.now().add(const Duration(seconds: 20));
  while (!done && error == null && DateTime.now().isBefore(end)) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await t.pump(const Duration(milliseconds: 10));
  }
  if (!done) throw TestFailure('${error ?? 'work did not finish'}');
}

Future<void> loadFonts() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  Future<ByteData> read(String p) async =>
      ByteData.sublistView(File(p).readAsBytesSync());
  await (FontLoader(
    'Schibsted Grotesk',
  )..addFont(read('assets/fonts/SchibstedGrotesk.ttf'))).load();
  final root = Platform.environment['FLUTTER_ROOT'];
  final icons =
      '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf';
  if (File(icons).existsSync()) {
    await (FontLoader('MaterialIcons')..addFont(read(icons))).load();
  }
}

void main() {
  setUpAll(loadFonts);

  testWidgets('welcome', (t) async {
    String? made;
    await show(t, null, WelcomePage(onCreate: (n) => made = n));
    await shoot(t, '01-welcome');
    await t.tap(find.text('Start'));
    expect(made, isNull);
    await t.enterText(find.byType(TextField), 'Aino');
    await t.pump();
    await t.tap(find.text('Start'));
    expect(made, 'Aino');
    await show(t, null, WelcomePage(onCreate: (_) {}), text: 2);
    await shoot(t, '01-welcome-large-text');
  });

  testWidgets('a whole conversation through the interface', (t) async {
    late Device a, b, c;
    late String g;
    await go(t, () async {
      final relay = await startRelay();
      a = Device('Aino', [relay.url]);
      b = Device('Ben Okafor', [relay.url]);
      c = Device('Caro', [relay.url]);
    });

    await show(t, a.engine, const HomePage());
    expect(find.text('Add your first person'), findsOneWidget);
    await shoot(t, '02-empty');

    // Aino shows an invite, Ben uses it, and her screen opens the chat.
    await t.tap(find.text('Invite someone'));
    await settle(t);
    await settle(t);
    await shoot(t, '03-invite');
    String? copied;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );
    await t.ensureVisible(find.text('Copy invite'));
    await t.tap(find.text('Copy invite'));
    await settle(t);
    expect(copied, startsWith('supi:'));

    await show(t, b.engine, const AddPage(camera: false));
    await t.enterText(find.byType(TextField), 'supi:abc');
    await t.pump();
    await t.tap(find.text('Continue'));
    await settle(t);
    expect(find.textContaining('incomplete'), findsOneWidget);
    await t.enterText(find.byType(TextField), copied!);
    await t.pump();
    await t.tap(find.text('Continue'));
    await settle(t);
    await shoot(t, '04-add');
    await t.tap(find.widgetWithText(FilledButton, 'Add'));
    await settle(t);
    expect(find.byType(ChatPage), findsOneWidget);
    await go(t, () => until(() => a.engine.contacts.length == 1));

    // Type and send with the real composer.
    final ab = b.engine.me, ba = a.engine.me;
    await show(t, a.engine, ChatPage(ab));
    await t.enterText(find.byType(TextField), 'Are you still up for Saturday?');
    await t.pump();
    await t.tap(find.byTooltip('Send'));
    await settle(t);
    await go(t, () => until(() => b.texts(ba).length == 1));
    late String asked;
    await go(t, () async {
      await b.engine.markRead(ba);
      asked = b.engine.messages(ba).first.id;
      await b.engine.sendText(
        ba,
        'Yes! I can drive. Leaving around nine so we beat the traffic, if that is not too early for you.',
        replyTo: asked,
      );
      await until(() => a.texts(ab).length == 2);
      await until(() => a.engine.message(asked)!.status == Delivery.read);
      await b.engine.sendText(ba, 'I have room for two more');
      await until(() => a.texts(ab).length == 3);
      await a.engine.sendText(ab, 'Nine is perfect');
      await until(() => b.texts(ba).length == 4);
      final last = a.engine.messages(ab).first.id;
      await until(() => a.engine.message(last)!.status == Delivery.delivered);
      await b.goOffline();
      final sent = await a.engine.sendText(ab, 'Bringing the good coffee');
      await until(() => a.engine.message(sent)!.status == Delivery.sent);
      a.engine.db.execute("UPDATE outbox SET due = 9e15");
    });
    await settle(t);
    // Freeze one message in the waiting state to show all four together.
    a.engine.db.execute(
      "INSERT INTO messages(id, chat, sender, kind, body, at, status) VALUES('w', ?, ?, 'text', 'See you then', ?, 0)",
      [ab, a.engine.me, DateTime.now().millisecondsSinceEpoch],
    );
    await show(t, a.engine, ChatPage(ab));
    await shoot(t, '05-chat');
    expect(t.getTopRight(find.text('Nine is perfect')).dx, greaterThan(250));
    expect(
      t.getTopLeft(find.text('I have room for two more')).dx,
      lessThan(40),
    );
    await show(t, a.engine, ChatPage(ab), dark: true);
    await shoot(t, '05-chat-dark');
    await show(t, a.engine, ChatPage(ab), text: 2);
    await shoot(t, '05-chat-large-text');

    await show(t, a.engine, ChatPage(ab));
    await t.longPress(find.text('Nine is perfect'));
    await settle(t);
    await shoot(t, '06-actions');
    expect(find.text('Delete for everyone'), findsOneWidget);

    await show(t, a.engine, ContactPage(ab));
    await shoot(t, '07-contact');
    await show(t, a.engine, SafetyPage(ab));
    await settle(t);
    await t.tap(find.text('They match'));
    await settle(t);
    expect(a.engine.contact(ab)!.verified, isTrue);
    await shoot(t, '08-safety');

    await go(t, () async {
      b.comeOnline();
      await befriend(a, c);
      g = await a.engine.createGroup('Cabin weekend', [ab, c.engine.me]);
      await until(() => c.engine.group(g) != null);
      await c.engine.sendText(g, 'Who is bringing the sauna wood?');
      await c.engine.sendText(g, 'Last year we ran out by Sunday');
      await until(() => a.texts(g).length == 2);
    });
    await show(t, a.engine, const HomePage());
    await shoot(t, '09-home');
    await show(t, a.engine, const HomePage(), dark: true);
    await shoot(t, '09-home-dark');
    await t.tap(find.text('New chat'));
    await settle(t);
    await shoot(t, '10-new');
    await show(t, a.engine, ChatPage(g));
    await shoot(t, '11-group');
    await settle(t);
    expect(a.engine.chat(g)!.unread, 0);
    await show(t, a.engine, GroupPage(g));
    await shoot(t, '12-group-info');
    await show(t, a.engine, const NewGroupPage());
    await shoot(t, '13-new-group');
    await show(t, a.engine, const SettingsPage());
    await shoot(t, '14-settings');
    await show(t, a.engine, const RelaysPage());
    await shoot(t, '15-relays');

    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await a.goOffline();
      await b.goOffline();
      await c.goOffline();
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('attachments through the interface', (t) async {
    late Device a, b;
    late Uint8List jpg;
    late Media photo;
    await go(t, () async {
      final relay = await startRelay();
      a = Device('Aino', [relay.url]);
      b = Device('Ben', [relay.url]);
      await befriend(a, b);
      // A large transparent picture with hidden details.
      final big = img.Image(width: 2400, height: 1800, numChannels: 4);
      for (final p in big) {
        p.setRgba(
          p.x * 255 ~/ 2400,
          120,
          p.y * 255 ~/ 1800,
          p.y < 200 ? 0 : 255,
        );
      }
      big.textData = {'Location': 'SECRETPLACE'};
      final raw = img.encodePng(big, level: 1);
      expect(latin1.decode(raw), contains('SECRETPLACE'));
      (photo, jpg) = await preparePhoto(raw);
      // Phones store upright pictures sideways, with a note to turn them.
      final sideways = img.Image(width: 2000, height: 1000)
        ..exif.imageIfd.orientation = 6;
      final (turned, bytes) = await preparePhoto(img.encodeJpg(sideways));
      expect((turned.width, turned.height), (800, 1600));
      expect(jpegSize(bytes), (800, 1600));
    });
    expect((photo.width, photo.height), (1600, 1200));
    expect(jpegSize(jpg), (1600, 1200));
    expect(latin1.decode(jpg), isNot(contains('SECRETPLACE')));
    expect(latin1.decode(jpg), isNot(contains('Exif')));
    // Clear areas become white, not black.
    expect(img.decodeJpg(jpg)!.getPixel(800, 10).g, greaterThan(240));

    final ab = b.engine.me, ba = a.engine.me;
    await show(t, a.engine, PreviewPage(photo, bytes: jpg));
    await settle(t);
    await shoot(t, '17-preview');
    late String voice;
    await go(t, () async {
      await a.engine.sendMedia(ab, photo, jpg, caption: 'Our spot');
      final sound = Uint8List(9000);
      voice = await b.engine.sendMedia(
        ba,
        Media(
          kind: MediaKind.voice,
          name: 'voice.aac',
          size: 9000,
          seconds: 14,
          bars: [for (var i = 0; i < voiceBars; i++) (i * 7) % 16],
        ),
        sound,
      );
      await until(() => a.engine.mediaBytes(voice) != null);
      final doc = Uint8List(48000);
      await b.engine.sendMedia(
        ba,
        Media(
          kind: MediaKind.file,
          name: 'Cabin packing list.pdf',
          size: 48000,
        ),
        doc,
        replyTo: voice,
      );
      await until(() => a.engine.messages(ab).length >= 4);
      await until(
        () =>
            b.engine.mediaBytes(b.engine.messages(ba).last.id) != null ||
            b.engine.db
                .select('SELECT 1 FROM media WHERE data IS NULL')
                .isEmpty,
      );
    });
    for (final (name, dark, text) in [
      ('18-media', false, 1.0),
      ('18-media-dark', true, 1.0),
      ('18-media-large-text', false, 2.0),
    ]) {
      await show(t, a.engine, ChatPage(ab), dark: dark, text: text);
      await settle(t);
      await shoot(t, name);
    }
    await show(t, a.engine, ChatPage(ab));
    expect(find.byTooltip('Play voice message'), findsOneWidget);
    expect(find.byTooltip('Record voice message'), findsOneWidget);
    expect(find.text('Cabin packing list.pdf'), findsOneWidget);
    await t.longPress(find.text('Our spot'));
    await settle(t);
    expect(find.text('Save to phone'), findsOneWidget);
    await show(t, a.engine, ChatPage(ab));
    await t.tap(find.byTooltip('Attach'));
    await settle(t);
    await shoot(t, '19-attach');
    await show(t, a.engine, const HomePage());
    expect(find.text('Cabin packing list.pdf'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await a.goOffline();
      await b.goOffline();
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('profile picture', (t) async {
    late Device a, b;
    late ui.Image photo;
    await go(t, () async {
      final relay = await startRelay();
      a = Device('Aino', [relay.url]);
      b = Device('Ben', [relay.url]);
      await befriend(a, b);
      // Red on the left, green in the middle, blue on the right.
      final wide = img.Image(width: 900, height: 300);
      for (final p in wide) {
        p.setRgb(
          p.x < 300 ? 255 : 0,
          p.x ~/ 300 == 1 ? 255 : 0,
          p.x >= 600 ? 255 : 0,
        );
      }
      final codec = await ui.instantiateImageCodec(img.encodePng(wide));
      photo = (await codec.getNextFrame()).image;
    });
    await show(t, a.engine, const SettingsPage());
    Uint8List? made;
    unawaited(
      push<Uint8List>(
        t.element(find.byType(SettingsPage)),
        CropPage(photo),
      ).then((v) => made = v),
    );
    await settle(t);
    await shoot(t, '20-crop');
    // Pull the right hand side into the window.
    await t.drag(find.byType(InteractiveViewer), const Offset(-1000, 0));
    await settle(t);
    await t.tap(find.text('Use picture'));
    await settle(t);
    await settle(t);
    expect(isPicture(made!), isTrue);
    final middle = img.decodeJpg(made!)!.getPixel(128, 128);
    expect(middle.b, greaterThan(200));
    expect(middle.g, lessThan(60));

    await go(t, () async {
      await a.engine.setPicture(made);
      await until(() => b.engine.picture(a.engine.me) != null);
    });
    await settle(t);
    await shoot(t, '20-settings');
    await t.tap(find.byTooltip('Change profile picture'));
    await settle(t);
    expect(find.text('Remove picture'), findsOneWidget);
    await show(t, b.engine, const HomePage());
    await settle(t);
    await shoot(t, '20-home');
    expect(find.byType(Image), findsOneWidget);
    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await a.goOffline();
      await b.goOffline();
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('notifications', (t) async {
    final calls = <(String, Object?)>[];
    var on = false, unrestricted = false;
    String? tapped;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(system, (
      call,
    ) async {
      calls.add((call.method, call.arguments));
      if (call.method == 'enable') on = true;
      if (call.method == 'disable') on = false;
      return switch (call.method) {
        'status' || 'enable' || 'disable' => {
          'on': on,
          'allowed': true,
          'unrestricted': unrestricted,
          'noticed': true,
        },
        'posted' => <String>[],
        'takeChat' => tapped,
        _ => null,
      };
    });
    void life(AppLifecycleState s, Notifier n) {
      t.binding.handleAppLifecycleStateChanged(s);
      n.onLifecycle(s);
    }

    List<Object?> of(String method) => [
      for (final (m, a) in calls)
        if (m == method) a,
    ];

    late Device a, b;
    final n = Notifier(supported: true);
    await go(t, () async {
      final relay = await startRelay();
      a = Device('Aino', [relay.url]);
      b = Device('Ben', [relay.url]);
      await befriend(a, b);
      await n.start();
      n.attach(a.engine);
    });
    final ab = b.engine.me, ba = a.engine.me;
    life(AppLifecycleState.resumed, n);
    await show(t, a.engine, HomePage(notifier: n));
    await shoot(t, '21-offer');
    await t.tap(find.text('Turn on'));
    await settle(t);
    expect(n.on, isTrue);
    expect(of('battery'), hasLength(1));
    expect(find.text('Turn on'), findsNothing);
    await show(t, a.engine, SettingsPage(notifier: n));
    expect(find.text('Allow background use'), findsOneWidget);
    await t.tap(find.textContaining('Waiting for messages'));
    await settle(t);
    expect(of('notice'), hasLength(1));
    await shoot(t, '21-settings');

    Future<void> receive(String text) => go(t, () async {
      await b.engine.sendText(ba, text);
      await until(() => a.texts(ab).contains(text));
    });

    // Quiet while the app is on screen.
    await receive('one');
    await settle(t);
    expect(of('post'), isEmpty);

    life(AppLifecycleState.paused, n);
    expect(a.engine.pool.background, isTrue);
    await receive('SECRETTEXT');
    await settle(t);
    expect(of('hold'), isNotEmpty);
    final post = of('post').single as Map;
    expect(post['title'], 'Ben');
    expect(post['text'], '2 new messages');
    expect('$calls', isNot(contains('SECRETTEXT')));

    // Reading takes the notification away.
    life(AppLifecycleState.resumed, n);
    expect(a.engine.pool.background, isFalse);
    expect(of('cancel'), isEmpty);
    await go(t, () => a.engine.markRead(ab));
    await settle(t);
    expect(of('cancel'), [ab]);

    // Switched off means silent.
    await go(t, n.disable);
    life(AppLifecycleState.paused, n);
    await receive('three');
    await settle(t);
    expect(of('post'), hasLength(1));

    tapped = ab;
    await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      system.name,
      system.codec.encodeMethodCall(const MethodCall('open')),
      (_) {},
    );
    await settle(t);
    expect(n.toOpen, ab);
    life(AppLifecycleState.resumed, n);
    n.detach();
    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await a.goOffline();
      await b.goOffline();
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('the app from start to first chat', (t) async {
    late Device b;
    late String relay;
    final dir = Directory.systemTemp.createTempSync('burrow_root');
    final key = randomBytes(32);
    await go(t, () async {
      relay = (await startRelay()).url;
      b = Device('Ben', [relay]);
    });
    session.relays = [relay];
    t.view.physicalSize = const Size(780, 1688);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(const Root());
    await settle(t);
    expect(find.text('Start'), findsNothing);

    // The first page is empty until the data has been opened.
    await go(
      t,
      () =>
          session.load(open: () async => openEncrypted('${dir.path}/db', key)),
    );
    await settle(t);
    await t.enterText(find.byType(TextField), 'Aino');
    await t.pump();
    await t.tap(find.text('Start'));
    await settle(t);
    expect(find.text('Add your first person'), findsOneWidget);

    final a = session.engine!;
    await go(t, () async {
      await b.engine.acceptInvite(Invite.parse(await a.createInvite()));
      await until(() => a.isQuantumSafe(b.engine.me));
    });
    await settle(t);
    expect(find.text('Ben'), findsOneWidget);

    // A tapped notification opens its chat, on top of whatever was there.
    await t.tap(find.byTooltip('Settings'));
    await settle(t);
    notifier.open(b.engine.me);
    await settle(t);
    expect(find.byType(ChatPage), findsOneWidget);
    expect(notifier.toOpen, isNull);
    await t.pageBack();
    await settle(t);
    expect(find.text('Chats'), findsOneWidget);

    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await a.close();
      await b.goOffline();
    });
    dir.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('group calls', (t) async {
    late Device a, b, c;
    late String g;
    final lines = <Calls, List<FakeLine>>{};
    Calls other(Device d) {
      final made = <FakeLine>[];
      final x = Calls(
        supported: false,
        microphone: FakeLine.hold,
        open: (video, _) async {
          final l = FakeLine(video);
          made.add(l);
          return l;
        },
      )..attach(d.engine);
      lines[x] = made;
      return x;
    }

    late Calls bens, cais;
    final mine = lines[calls] = [];
    calls.replaceSound((video, _) async {
      final l = FakeLine(video);
      mine.add(l);
      return l;
    }, FakeLine.hold);
    void connect() {
      for (final l in lines.values.expand((l) => l)) {
        if (!l.closed && l.theirs != null) l.onPath?.call(true);
      }
    }

    await go(t, () async {
      final relay = await startRelay();
      a = Device('Aino', [relay.url]);
      b = Device('Ben', [relay.url]);
      c = Device('Cai', [relay.url]);
      await befriend(a, b);
      await befriend(a, c);
      g = await a.engine.createGroup('Trip', [b.engine.me, c.engine.me]);
      await until(
        () =>
            b.engine.group(g) != null &&
            c.engine.group(g) != null &&
            b.engine.isQuantumSafe(c.engine.me) &&
            c.engine.isQuantumSafe(b.engine.me),
      );
      calls.attach(a.engine);
      bens = other(b);
      cais = other(c);
      await bens.startGroup(g);
      await until(() => calls.current?.stage == CallStage.incoming);
    });
    await show(t, a.engine, ChatPage(g));
    expect(find.text('Group call from Ben'), findsOneWidget);
    await shoot(t, '50-group-incoming');
    await t.tap(find.text('Decline'));
    await settle(t);
    await t.pump(const Duration(seconds: 3));
    await settle(t);

    // Declined, but it is still on.
    expect(find.text('1 person in a call'), findsOneWidget);
    await shoot(t, '51-group-ongoing');
    await t.tap(find.text('Join'));
    await go(t, () async {
      await until(() => mine.isNotEmpty && mine.last.theirs != null);
      connect();
      await cais.answer();
      await until(() => calls.current!.peers.length == 2);
    });
    await settle(t);
    await shoot(t, '52-group-connecting');
    await go(t, () async {
      await until(
        () => mine.length == 2 && mine.every((l) => l.theirs != null),
      );
      connect();
    });
    await settle(t);
    expect(find.text('Connecting…'), findsNothing);
    expect(find.text('Cai'), findsOneWidget);
    await shoot(t, '53-group-talking');
    t.view.physicalSize = const Size(640, 1136);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    await settle(t);
    await shoot(t, '54-group-large');
    await t.ensureVisible(find.text('Hang up'));
    await t.tap(find.text('Hang up'));
    await settle(t);
    await show(t, a.engine, GroupPage(g));
    await t.pump(const Duration(seconds: 3));
    await settle(t);
    expect(find.text('Group call'), findsOneWidget);
    await shoot(t, '55-group-page');
    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      for (final x in [calls, bens, cais]) {
        await x.detach();
      }
      for (final d in [a, b, c]) {
        await d.goOffline();
      }
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('video call', (t) async {
    late Device a, b;
    final mine = <FakeLine>[], theirs = <FakeLine>[];
    final bens = Calls(
      supported: false,
      open: (video, _) async {
        final l = FakeLine(video);
        theirs.add(l);
        return l;
      },
      microphone: FakeLine.hold,
    );
    calls.replaceSound((video, _) async {
      final l = FakeLine(video);
      mine.add(l);
      return l;
    }, FakeLine.hold);
    await go(t, () async {
      final relay = await startRelay();
      a = Device('Aino', [relay.url]);
      b = Device('Ben', [relay.url]);
      await befriend(a, b);
      calls.attach(a.engine);
      bens.attach(b.engine);
    });
    await show(t, a.engine, ChatPage(b.engine.me));
    await go(t, () async {
      await bens.start(a.engine.me, video: true);
      await until(() => calls.current?.stage == CallStage.incoming);
    });
    await settle(t);
    expect(find.text('Incoming video call'), findsOneWidget);
    await shoot(t, '70-video-incoming');
    await t.tap(find.text('Camera off'));
    await go(t, () async {
      await until(() => theirs.single.theirs != null);
      mine.single.onPath!(true);
      theirs.single.onPath!(true);
    });
    await settle(t);
    expect(find.bySemanticsLabel('Video of Ben'), findsOneWidget);
    expect(find.bySemanticsLabel('Your own video'), findsNothing);
    await t.tap(find.text('Camera'));
    await go(t, () => until(() => bens.current!.theirCamera));
    await settle(t);
    expect(find.bySemanticsLabel('Your own video'), findsOneWidget);
    await shoot(t, '71-video');
    await t.tap(find.text('Turn'));
    await settle(t);
    expect(mine.single.flips, 1);
    t.view.physicalSize = const Size(640, 1136);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    await settle(t);
    await shoot(t, '72-video-large');
    t.view.physicalSize = const Size(1688, 780);
    t.platformDispatcher.textScaleFactorTestValue = 1;
    await settle(t);
    await shoot(t, '73-video-wide');
    t.view.physicalSize = const Size(780, 1688);
    await go(t, () async {
      await bens.camera();
      await until(() => !calls.current!.theirCamera);
    });
    await settle(t);
    await shoot(t, '74-video-only-me');
    await t.tap(find.text('Camera'));
    await settle(t);
    // Back to how a voice call looks.
    expect(find.bySemanticsLabel('Your own video'), findsNothing);
    await shoot(t, '75-video-none');
    await t.tap(find.text('Hang up'));
    await go(t, () => until(() => bens.current?.isOver ?? true));
    await t.pump(const Duration(seconds: 6));
    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await calls.detach();
      await bens.detach();
      await a.goOffline();
      await b.goOffline();
    });
  });

  testWidgets(
    'videos and big files in a chat',
    (t) async {
      late Device a, b;
      late MiniRelay relay;
      final still = img.encodeJpg(
        img.fill(
          img.Image(width: 400, height: 225),
          color: img.ColorRgb8(90, 140, 120),
        ),
      );
      final usual = autoLoadBytes;
      autoLoadBytes = 2000000;
      addTearDown(() => autoLoadBytes = usual);
      Stream<List<int>> data(int n) => Stream.value(Uint8List(n)..[0] = 1);
      await go(t, () async {
        relay = await startRelay();
        a = Device('Aino', [relay.url]);
        b = Device('Ben', [relay.url]);
        await befriend(a, b);
        final toA = a.engine.me;
        await b.engine.sendLarge(
          toA,
          Media(
            kind: MediaKind.video,
            name: 'video.mp4',
            size: 300000,
            width: 1280,
            height: 720,
            seconds: 75,
            poster: still,
          ),
          data(300000),
          caption: 'The lake this morning',
        );
        await b.engine.sendLarge(
          toA,
          Media(
            kind: MediaKind.video,
            name: 'video.mp4',
            size: 2100001,
            width: 720,
            height: 1280,
            seconds: 190,
          ),
          data(2100001),
        );
        await b.engine.sendLarge(
          toA,
          const Media(kind: MediaKind.file, name: 'Plans.zip', size: 2100001),
          data(2100001),
        );
        await until(
          () =>
              a.engine.messages(b.engine.me).where((m) => m.isLive).length == 3,
          limit: const Duration(seconds: 40),
        );
        await until(
          () => a.engine
              .messages(b.engine.me)
              .any((m) => m.media?.state == MediaState.ready),
        );
      });
      await show(t, a.engine, ChatPage(b.engine.me));
      expect(find.text('1:15'), findsOneWidget);
      expect(find.text('3:10, 2.1 MB'), findsOneWidget);
      expect(find.text('2.1 MB, tap to load'), findsOneWidget);
      await shoot(t, '80-videos');
      // Without the relay, the transfer stays where it is: a third of the way.
      await go(t, relay.stop);
      final file = a.engine
          .messages(b.engine.me)
          .firstWhere((m) => m.media?.kind == MediaKind.file);
      for (var n = 1; n <= 31; n++) {
        a.engine.db.execute('INSERT INTO pieces VALUES(?,?,?)', [
          file.id,
          n,
          Uint8List(1),
        ]);
      }
      await t.tap(find.text('2.1 MB, tap to load'));
      await settle(t);
      expect(find.textContaining('loading'), findsOneWidget);
      await shoot(t, '81-loading');
      await t.pumpWidget(const SizedBox());
      await go(t, () async {
        await a.goOffline();
        await b.goOffline();
      });
    },
    timeout: const Timeout(Duration(minutes: 3)),
    tags: 'slow',
  );

  testWidgets('emoji and own name', (t) async {
    late Device a, b;
    await go(t, () async {
      final relay = await startRelay();
      a = Device('Aino', [relay.url]);
      b = Device('Ben', [relay.url]);
      await befriend(a, b);
    });
    final ab = b.engine.me, ba = a.engine.me;
    await show(t, a.engine, ChatPage(ab));
    await t.enterText(find.byType(TextField), 'ab');
    final field = t.widget<TextField>(find.byType(TextField)).controller!;
    field.selection = const TextSelection.collapsed(offset: 1);
    await t.tap(find.byTooltip('Emoji'));
    await settle(t);
    expect(find.byType(EmojiPanel), findsOneWidget);
    await shoot(t, '40-emoji');
    await t.tap(find.text('😀'));
    await t.pump();
    expect(field.text, 'a😀b');
    await t.tap(find.byTooltip('Delete'));
    await t.pump();
    expect(field.text, 'ab');

    // Held down, a hand comes in every skin tone.
    await t.tap(find.byTooltip('People'));
    await settle(t);
    await t.longPress(find.text('👋'));
    await settle(t);
    await shoot(t, '41-tones');
    await t.tap(find.text('👋🏽'));
    await settle(t);
    expect(field.text, 'a👋🏽b');
    await t.tap(find.byTooltip('Send'));
    await settle(t);
    await go(t, () => until(() => b.texts(ba).contains('a👋🏽b')));

    // Back closes the emoji first. What was used is offered next time.
    await t.binding.handlePopRoute();
    await settle(t);
    expect(find.byType(EmojiPanel), findsNothing);
    expect(find.byType(ChatPage), findsOneWidget);
    await t.tap(find.byTooltip('Emoji'));
    await settle(t);
    expect(
      find.descendant(of: find.byType(EmojiPanel), matching: find.text('👋🏽')),
      findsOneWidget,
    );
    await t.tap(find.byType(TextField));
    await settle(t);
    expect(find.byType(EmojiPanel), findsNothing);

    // Any emoji can be a reaction.
    await t.longPress(find.text('a👋🏽b'));
    await settle(t);
    await t.tap(find.byTooltip('More emoji'));
    await settle(t);
    await t.tap(find.byTooltip('Animals and nature'));
    await settle(t);
    await t.tap(find.text('🦝'));
    await settle(t);
    await go(
      t,
      () => until(() => b.newest(ba)!.reactions.values.contains('🦝')),
    );

    expect(withTone('☝️', 0), '☝🏻');
    expect(withTone('👩‍🚀', 4), '👩🏿‍🚀');
    final all = emojiGroups.values.expand((g) => g.split(' ')).toList();
    expect(all, hasLength(greaterThan(1500)));
    expect(all.toSet(), hasLength(all.length));

    await show(t, a.engine, const SettingsPage());
    await shoot(t, '42-settings');
    await t.tap(find.text('Aino'));
    await settle(t);
    await t.enterText(find.byType(TextField), 'Aino K');
    await t.testTextInput.receiveAction(TextInputAction.done);
    await settle(t);
    if (find.byType(AlertDialog).evaluate().isNotEmpty) {
      await t.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextButton).last,
        ),
      );
      await settle(t);
    }
    expect(a.engine.name, 'Aino K');
    await show(t, a.engine, const SettingsPage(), dark: true, text: 1.6);
    await shoot(t, '43-settings-dark-large');
    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await a.goOffline();
      await b.goOffline();
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('app lock', (t) async {
    final native = <(String, Object?)>[];
    bool? tooLate = false;
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(system, (
      call,
    ) async {
      native.add((call.method, call.arguments));
      return call.method == 'back' ? tooLate : null;
    });
    // In the order in which Android reports them.
    void life(List<AppLifecycleState> states) {
      for (final s in states) {
        t.binding.handleAppLifecycleStateChanged(s);
      }
    }

    const leave = [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];
    const back = [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ];
    Safe.memory = 64;
    Safe.pause = (_) async {};
    late Device b;
    late String relay;
    final dir = Directory.systemTemp.createTempSync('burrow_root');
    final key = randomBytes(32);
    Future<Database> open() async => openEncrypted('${dir.path}/db', key);
    await go(t, () async {
      relay = (await startRelay()).url;
      b = Device('Ben', [relay]);
    });
    lock.supported = true;
    addTearDown(() => lock.supported = false);
    life([AppLifecycleState.resumed]);
    session.relays = [relay];
    session.engine = null;
    t.view.physicalSize = const Size(780, 1688);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await go(t, () => session.load(open: open));
    session.create('Aino');
    final a = session.engine!;
    final ab = b.engine.me, ba = a.me;
    await go(t, () async {
      await b.engine.acceptInvite(Invite.parse(await a.createInvite()));
      await until(() => a.isQuantumSafe(ab) && b.engine.isQuantumSafe(ba));
      await b.engine.sendText(ba, 'an old secret');
      await until(() => a.chat(ab)!.unread == 1);
    });
    await t.pumpWidget(const Root());
    await settle(t);
    expect(find.byTooltip('Lock now'), findsNothing);

    // Setting a passphrase.
    await t.tap(find.byTooltip('Settings'));
    await settle(t);
    await t.tap(find.text('App lock'));
    await settle(t);
    await t.enterText(find.byType(TextField).at(0), 'short');
    await t.enterText(find.byType(TextField).at(1), 'shorter');
    await t.tap(find.text('Save'));
    await settle(t);
    expect(find.textContaining('at least 8'), findsOneWidget);
    expect(find.textContaining('not the same'), findsOneWidget);
    await shoot(t, '60-lock-set');
    await t.enterText(find.byType(TextField).at(0), 'correct horse');
    await t.enterText(find.byType(TextField).at(1), 'correct horse');
    await t.tap(find.text('Save'));
    await go(t, () => until(() => lock.on));
    await settle(t);
    expect(find.text('After 5 minutes away'), findsOneWidget);
    await t.tap(find.text('App lock'));
    await settle(t);
    await t.tap(find.text('After 1 minute away'));
    await settle(t);
    expect(a.db.get('lockAfter'), '60');
    await shoot(t, '61-lock-settings');

    // A short absence hides the page and shows it again.
    life(leave);
    await t.pump();
    expect(native.last, ('leave', 60000));
    expect(lock.closed, isTrue);
    life(back);
    await settle(t);
    expect(lock.closed, isFalse);
    expect(find.text('Lock now'), findsOneWidget);

    // A chat is open, with something half written, when the time is up.
    notifier.open(ab);
    await settle(t);
    expect(find.text('an old secret'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'half written');
    life(leave);
    lock.now();
    await t.pump();
    expect(a.safe.locked, isTrue);
    expect(find.byType(ChatPage, skipOffstage: false), findsNothing);
    life(back);
    await settle(t);
    expect(find.text('Supi is locked'), findsOneWidget);
    expect(find.textContaining('secret', skipOffstage: false), findsNothing);
    await shoot(t, '62-locked');

    // What arrives meanwhile is neither shown nor counted as read. A tapped
    // notification waits for the passphrase.
    await go(t, () async {
      await b.engine.sendText(ba, 'are you there');
      await until(() => a.chat(ab)!.unread == 1);
    });
    notifier.open(ab);
    await settle(t);
    expect(find.byType(ChatPage), findsNothing);

    // A call can be taken, and does not open anything.
    final bens = Calls(
      supported: false,
      open: (video, _) async => FakeLine(),
      microphone: FakeLine.hold,
    );
    calls.replaceSound((video, _) async => FakeLine(), FakeLine.hold);
    bens.attach(b.engine);
    await go(t, () async {
      await bens.start(ba);
      await until(() => calls.current?.stage == CallStage.incoming);
    });
    await settle(t);
    expect(find.text('Ben'), findsWidgets);
    await shoot(t, '63-locked-call');
    await t.tap(find.text('Answer'));
    await settle(t);
    await calls.show(false);
    await settle(t);
    expect(find.text('Supi is locked'), findsOneWidget);
    expect(find.byType(ChatPage), findsNothing);
    await go(t, bens.hangUp);
    await go(t, () => until(() => calls.current == null));

    await t.enterText(find.byType(TextField), 'wrong');
    await t.pump();
    await t.tap(find.text('Unlock'));
    await go(t, () => until(() => a.db.get('safe.tries') == '1'));
    await settle(t);
    expect(find.text('That is not the passphrase.'), findsOneWidget);
    await shoot(t, '64-wrong');
    await t.enterText(find.byType(TextField), 'correct horse');
    await t.pump();
    await t.tap(find.text('Unlock'));
    await go(t, () => until(() => !lock.locked));
    await settle(t);
    expect(find.text('are you there'), findsOneWidget);
    expect(find.text('half written'), findsOneWidget);
    expect(a.chat(ab)!.unread, 0);

    // Coming back too late, or without knowing how late.
    for (final answer in [true, null]) {
      tooLate = answer;
      life([...leave, ...back]);
      await settle(t);
      expect(lock.locked, isTrue);
      await go(t, () async => expect(await lock.unlock('correct horse'), true));
      await settle(t);
    }
    // Leaving again before the answer would make a long absence look short.
    tooLate = false;
    life([...leave, ...back, ...leave, ...back]);
    await settle(t);
    expect(lock.locked, isTrue);
    await go(t, () => lock.unlock('correct horse'));
    await settle(t);
    await shoot(t, '65-home-with-lock');
    await t.tap(find.byTooltip('Lock now'));
    await settle(t);
    expect(find.text('Supi is locked'), findsOneWidget);

    // Large letters and a small screen.
    t.platformDispatcher.textScaleFactorTestValue = 2;
    t.view.physicalSize = const Size(640, 1136);
    await settle(t);
    await shoot(t, '66-locked-large');
    t.platformDispatcher.clearAllTestValues();

    await t.pumpWidget(const SizedBox());
    lock.attach(null);
    notifier.detach();
    await go(t, () async {
      await calls.detach();
      await bens.detach();
      await a.close();
      await b.goOffline();
    });
    dir.deleteSync(recursive: true);
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('calls', (t) async {
    final native = <(String, Object?)>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(system, (
      call,
    ) async {
      native.add((call.method, call.arguments));
      return null;
    });
    List<Object?> of(String method) => [
      for (final (m, a) in native)
        if (m == method) a,
    ];
    late Device a, b;
    late FakeLine line, other;
    // The interface belongs to Aino. Ben's phone runs beside it.
    final bens = Calls(
      supported: false,
      open: (video, _) async => other = FakeLine(),
      microphone: FakeLine.hold,
    );
    calls.replaceSound((video, _) async => line = FakeLine(), FakeLine.hold);
    await go(t, () async {
      final relay = await startRelay();
      a = Device('Aino', [relay.url]);
      b = Device('Ben', [relay.url]);
      await befriend(a, b);
      calls.attach(a.engine);
      bens.attach(b.engine);
    });
    final ab = b.engine.me;
    await show(t, a.engine, ChatPage(ab));
    await t.enterText(find.byType(TextField), 'half written');

    await t.tap(find.byTooltip('Call'));
    await go(t, () => until(() => calls.current?.stage == CallStage.ringing));
    await settle(t);
    expect(find.text('Ringing…'), findsOneWidget);
    await shoot(t, '30-ringing');
    await go(t, () async {
      await bens.answer();
      await until(() => line.theirs != null);
    });
    line.onPath!(true);
    other.onPath!(true);
    await t.pump(const Duration(seconds: 1));
    await settle(t);
    expect(find.textContaining('0:0'), findsOneWidget);
    await t.tap(find.text('Speaker'));
    await settle(t);
    expect(line.speaker, isTrue);
    await shoot(t, '31-talking');

    // The rest of the app can be used meanwhile, and nothing was lost.
    await t.tap(find.text('Back to chats'));
    await settle(t);
    expect(find.text('half written').hitTestable(), findsOneWidget);
    expect(find.textContaining('Return to call with Ben'), findsOneWidget);
    await shoot(t, '32-aside');
    await t.tap(find.textContaining('Return to call'));
    await settle(t);
    await t.tap(find.text('Hang up'));
    await settle(t);
    expect(find.text('Call ended'), findsOneWidget);
    await go(t, () => until(() => other.closed && line.closed));
    await t.pump(const Duration(seconds: 3));
    await settle(t);
    expect(find.textContaining('Voice call, '), findsOneWidget);
    expect(find.text('half written').hitTestable(), findsOneWidget);
    await shoot(t, '33-history');

    // An incoming call covers whatever is open.
    await go(t, () async {
      await bens.start(a.engine.me);
      await until(() => calls.current?.stage == CallStage.incoming);
    });
    await settle(t);
    await shoot(t, '34-incoming');
    await t.tap(find.text('Decline'));
    await settle(t);
    expect(find.text('Call declined'), findsOneWidget);
    await go(t, () => until(() => bens.current!.isOver));
    await t.pump(const Duration(seconds: 3));

    // Large letters and a small screen.
    await show(t, a.engine, HomePage(notifier: Notifier()), text: 2);
    t.view.physicalSize = const Size(640, 1136);
    await go(t, () async {
      await bens.start(a.engine.me);
      await until(() => calls.current?.stage == CallStage.incoming);
    });
    await settle(t);
    await shoot(t, '35-incoming-large');
    await t.ensureVisible(find.text('Answer'));
    await t.tap(find.text('Answer'));
    await settle(t);
    await shoot(t, '36-connecting-large');
    if (Platform.isAndroid) expect(of('ring'), isNotEmpty);

    await t.pumpWidget(const SizedBox());
    await go(t, () async {
      await calls.detach();
      await bens.detach();
      await a.goOffline();
      await b.goOffline();
    });
  }, timeout: const Timeout(Duration(minutes: 2)));

  testWidgets('unreadable data offers a way out', (t) async {
    await show(
      t,
      null,
      TroublePage(keyMissing: true, onRetry: () {}, onErase: () {}),
    );
    await shoot(t, '16-trouble');
  });
}
