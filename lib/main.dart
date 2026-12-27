import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqlite3/sqlite3.dart' show Database;

import 'call.dart';
import 'core/engine.dart';
import 'core/forwarder.dart';
import 'core/move.dart';
import 'core/relay_pool.dart';
import 'core/safe.dart';
import 'core/store.dart';
import 'lock.dart';
import 'move.dart';
import 'notify.dart';
import 'platform.dart';
import 'ui/call.dart';
import 'ui/chat.dart';
import 'ui/common.dart';
import 'ui/home.dart';
import 'ui/lock.dart';
import 'ui/move.dart';
import 'ui/theme.dart';
import 'ui/welcome.dart';
import 'wire.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks([
      'Schibsted Grotesk',
    ], await rootBundle.loadString('assets/fonts/OFL.txt'));
  });
  if (Platform.isAndroid) Safe.chip = PhoneChip();
  if (onDesktop) {
    Safe.memory = 65536;
    Safe.passes = 3;
  }
  // Loaded outside the interface, because the background service runs this
  // without a screen.
  unawaited(session.load());
  runApp(const Root());
}

final session = Session();
final notifier = Notifier();

/// What is running, whether or not anyone is looking at it.
class Session extends ChangeNotifier {
  Database? db;
  Engine? engine;
  Object? failure;

  /// Something to say on the welcome page.
  String? notice;

  /// An account on its way to or from another device.
  Mover? move;

  /// This device gave its account to another one.
  bool get movedAway => engine == null && db?.get('moved') != null;
  bool _heard = false;

  Future<void> load({Future<Database> Function() open = openDatabase}) async {
    try {
      if (!_heard) {
        _heard = true;
        await notifier.start();
      }
      final d = await open();
      await setSecureScreen(d.get('secure') != '0');
      db = d;
      failure = null;
      final e = d.get('moved') == null ? Engine.load(d) : null;
      if (e != null) _run(e);
    } catch (e) {
      failure = e;
    }
    notifyListeners();
  }

  /// Tests use their own relay. Null picks from the public ones.
  @visibleForTesting
  List<String>? relays;

  /// Tests have no WebRTC.
  @visibleForTesting
  bool directly = Platform.isAndroid || Platform.isIOS || onDesktop;

  void create(String name) {
    _run(Engine.create(db!, name, relays: relays));
    notifyListeners();
  }

  void _run(Engine e) {
    engine = e;
    if (directly) e.links.openWire = WebRtcWire.open;
    e.onUnlinked = () {
      notice =
          'This $device was removed from your account on your main device.';
      unawaited(erase(tell: false));
    };
    e.start();
    lock.attach(e);
    notifier.attach(e);
    calls.attach(e);
  }

  /// Closes the messenger and its database.
  Future<void> stop() async {
    final old = engine, d = db;
    engine = null;
    db = null;
    if (old == null) {
      d?.close();
      return notifyListeners();
    }
    // Perhaps locked, but still receiving.
    notifier.detach();
    await calls.detach();
    lock.attach(null);
    notifyListeners();
    await old.close();
  }

  /// Removes the account from this device.
  ///
  /// With [tell], the user's main device hears of it first, if it can.
  Future<void> erase({
    bool tell = true,
    @visibleForTesting Future<void> Function() wipe = eraseEverything,
    @visibleForTesting Future<Database> Function() open = openDatabase,
  }) async {
    if (tell) {
      notice = null;
      try {
        await engine?.sayGoodbye();
      } catch (_) {
        // Closed or full. The main device can still remove this one.
      }
    }
    await stop();
    try {
      await notifier.forget();
      // Pictures that were drawn stay in a cache of their own.
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
      await clearCache();
    } finally {
      try {
        await wipe();
      } finally {
        // When something is left, this shows a page that offers to try again.
        await load(open: open);
      }
    }
  }

  /// With the passphrase, if there is one.
  void leave(String? passphrase) =>
      _move(Mover.leaving(LeavingApp(this, passphrase), engine!.relays, _wire));

  /// Another device joins the account.
  void link(String? passphrase) =>
      _move(Mover.linking(LendingApp(this, passphrase), engine!.relays, _wire));

  void arrive(bool link) => _move(
    Mover.arriving(
      ArrivingApp(this),
      relays ?? (publicRelays.toList()..shuffle(Random.secure())),
      _wire,
      link: link,
    ),
  );

  static Future<Wire> _wire(Forward? forward) =>
      WebRtcWire.open(forward: forward);

  void _move(Mover m) {
    move = m;
    unawaited(keepScreenOn(true));
    notifyListeners();
  }

  Future<void> endMove() async {
    final m = move;
    move = null;
    unawaited(keepScreenOn(false));
    notifyListeners();
    await m?.cancel();
  }

  /// After a move that the other device did not finish.
  Future<void> stay() async {
    db!.execute("DELETE FROM kv WHERE k = 'moved'");
    db!.close();
    db = null;
    await load();
  }
}

class Root extends StatefulWidget {
  const Root({super.key});

  @override
  State<Root> createState() => _RootState();
}

class _RootState extends State<Root> with WidgetsBindingObserver {
  var navigator = GlobalKey<NavigatorState>();
  bool locked = false, moving = false;

  /// Whether there was an account. The background service may have loaded it
  /// before there was a screen.
  bool used = session.engine != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    session.addListener(_changed);
    lock.addListener(_locked);
    notifier.addListener(_openChat);
    HardwareKeyboard.instance.addHandler(_key);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    session.removeListener(_changed);
    lock.removeListener(_locked);
    notifier.removeListener(_openChat);
    HardwareKeyboard.instance.removeHandler(_key);
    super.dispose();
  }

  bool _key(KeyEvent _) {
    lock.active();
    return false;
  }

  /// Locking throws every page away, with all that is written on them.
  void _locked() {
    if (locked == lock.locked) return;
    // Somebody left the device alone before saying yes.
    if (lock.locked && (session.move?.canStillLeave ?? false)) {
      unawaited(session.endMove());
    }
    setState(() {
      locked = lock.locked;
      navigator = GlobalKey<NavigatorState>();
    });
    // Nothing is drawn while the app is not on screen, unless asked to.
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      WidgetsBinding.instance.scheduleForcedFrame();
    }
    if (!locked) _openChat();
  }

  void _changed() {
    if (moving != (session.move != null)) {
      moving = !moving;
      // The pages below belong to an account that is about to go or come.
      navigator = GlobalKey<NavigatorState>();
    } else if (used && session.engine == null && !moving) {
      // So do these, when it was removed.
      navigator = GlobalKey<NavigatorState>();
    }
    used = session.engine != null;
    setState(() {});
    _openChat();
  }

  /// Goes to the chat whose notification was tapped.
  void _openChat() {
    if (notifier.toOpen == null || lock.locked) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final id = notifier.toOpen;
      final nav = navigator.currentState;
      if (id == null || nav == null || session.engine == null) return;
      notifier.toOpen = null;
      if (session.engine!.chat(id) == null) return;
      nav.popUntil((r) => r.isFirst);
      nav.push<void>(MaterialPageRoute(builder: (_) => ChatPage(id)));
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // First, so that the pages below know whether anyone can see them.
    lock.onLifecycle(state);
    notifier.onLifecycle(state);
    calls.onLifecycle(state);
    if (state == AppLifecycleState.resumed) session.engine?.wake();
  }

  /// The back button puts a call aside instead of moving the pages under it.
  @override
  Future<bool> didPopRoute() async {
    if (calls.current == null || !calls.shown) {
      if (!lock.closed || lock.locked) return false;
      // Leaves the app, instead of moving the pages behind the lock.
      await SystemNavigator.pop();
      return true;
    }
    if (calls.current!.stage != CallStage.incoming) await calls.show(false);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final Widget page;
    if (session.move case final m?) {
      page = MovePage(m, onClose: session.endMove);
    } else if (session.failure != null) {
      page = TroublePage(
        keyMissing: session.failure is KeyMissing,
        onRetry: session.load,
        onErase: session.erase,
      );
    } else if (session.db == null) {
      page = const Scaffold();
    } else if (session.movedAway) {
      page = MovedAwayPage(onErase: session.erase, onStay: session.stay);
    } else if (session.engine == null) {
      page = WelcomePage(
        onCreate: session.create,
        onArrive: session.arrive,
        notice: session.notice,
      );
    } else if (lock.locked) {
      page = UnlockPage(onErase: session.erase);
    } else {
      page = HomePage(
        notifier: notifier,
        onLeave: session.leave,
        onLink: session.link,
        onErase: session.erase,
      );
    }
    return Listener(
      onPointerDown: (_) => lock.active(),
      onPointerHover: (_) => lock.active(),
      onPointerSignal: (_) => lock.active(),
      child: BurrowApp(
        engine: session.engine,
        home: page,
        navigator: navigator,
      ),
    );
  }
}

class BurrowApp extends StatelessWidget {
  const BurrowApp({
    super.key,
    required this.engine,
    required this.home,
    this.navigator,
  });

  final Engine? engine;
  final Widget home;
  final GlobalKey<NavigatorState>? navigator;

  @override
  // The same widgets in the same order with and without a profile. Otherwise
  // the navigator, which moves along by its key, keeps showing the old page.
  Widget build(BuildContext context) => EngineScope(
    engine: engine,
    child: MaterialApp(
      title: 'Supi',
      navigatorKey: navigator,
      debugShowCheckedModeBanner: false,
      theme: burrowTheme(Brightness.light),
      darkTheme: burrowTheme(Brightness.dark),
      home: home,
      builder: (_, child) => CallLayer(child: LockLayer(child: child!)),
    ),
  );
}
