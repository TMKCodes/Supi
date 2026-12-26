import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqlite3/sqlite3.dart' show Database;

import 'call.dart';
import 'core/engine.dart';
import 'core/store.dart';
import 'notify.dart';
import 'platform.dart';
import 'ui/call.dart';
import 'ui/chat.dart';
import 'ui/common.dart';
import 'ui/home.dart';
import 'ui/theme.dart';
import 'ui/welcome.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks([
      'Schibsted Grotesk',
    ], await rootBundle.loadString('assets/fonts/OFL.txt'));
  });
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
      final e = Engine.load(d);
      if (e != null) _run(e);
    } catch (e) {
      failure = e;
    }
    notifyListeners();
  }

  /// Tests use their own relay. Null picks from the public ones.
  @visibleForTesting
  List<String>? relays;

  void create(String name) {
    _run(Engine.create(db!, name, relays: relays));
    notifyListeners();
  }

  void _run(Engine e) {
    engine = e..start();
    notifier.attach(e);
    calls.attach(e);
  }

  Future<void> erase() async {
    await eraseEverything();
    await load();
  }
}

class Root extends StatefulWidget {
  const Root({super.key});

  @override
  State<Root> createState() => _RootState();
}

class _RootState extends State<Root> with WidgetsBindingObserver {
  final navigator = GlobalKey<NavigatorState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    session.addListener(_changed);
    notifier.addListener(_openChat);
  }

  void _changed() {
    setState(() {});
    _openChat();
  }

  /// Goes to the chat whose notification was tapped.
  void _openChat() {
    if (notifier.toOpen == null) return;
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
    notifier.onLifecycle(state);
    calls.onLifecycle(state);
    if (state == AppLifecycleState.resumed) session.engine?.wake();
  }

  /// The back button puts a call aside instead of moving the pages under it.
  @override
  Future<bool> didPopRoute() async {
    if (calls.current == null || !calls.shown) return false;
    if (calls.current!.stage != CallStage.incoming) await calls.show(false);
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final Widget page;
    if (session.failure != null) {
      page = TroublePage(
        keyMissing: session.failure is KeyMissing,
        onRetry: session.load,
        onErase: session.erase,
      );
    } else if (session.db == null) {
      page = const Scaffold();
    } else if (session.engine == null) {
      page = WelcomePage(onCreate: session.create);
    } else {
      page = HomePage(notifier: notifier);
    }
    return BurrowApp(engine: session.engine, home: page, navigator: navigator);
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
      builder: (_, child) => CallLayer(child: child!),
    ),
  );
}
