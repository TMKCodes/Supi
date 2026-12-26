import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'call.dart';
import 'core/engine.dart';
import 'core/models.dart';
import 'film.dart';
import 'lock.dart';
import 'platform.dart';

/// Tells the user about messages while the app is not on screen. The message
/// text never leaves the app, only the name of the chat.
class Notifier extends ChangeNotifier {
  Notifier({bool? supported}) : supported = supported ?? Platform.isAndroid;

  /// iOS allows this only through Apple's push service.
  final bool supported;

  bool on = false;

  /// Whether the phone lets this app show notifications at all.
  bool allowed = true;

  /// Whether the phone lets this app stay connected while it sleeps.
  bool unrestricted = true;

  /// Whether the notice that Android demands of the connection is visible.
  bool noticed = false;

  /// The chat whose notification was tapped, until it has been opened.
  String? toOpen;

  Engine? _engine;
  final _subs = <StreamSubscription<void>>[];
  Set<String> _posted = {};

  bool get _onScreen =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  Future<void> start() async {
    if (!supported) return;
    system.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'wake':
          _engine?.wake();
        case 'lock':
          lock.now();
        case 'film':
          Film.onProgress?.call(call.arguments as int);
        case 'open':
          await _takeChat();
        case 'answer':
          await calls.answer();
        case 'hangUp':
          await calls.hangUp();
      }
    });
    _posted = (await system.invokeListMethod<String>('posted') ?? []).toSet();
    await _takeChat();
    await refresh();
  }

  Future<void> _takeChat() async {
    final id = await system.invokeMethod<String>('takeChat');
    if (id != null) open(id);
  }

  void open(String chat) {
    toOpen = chat;
    notifyListeners();
  }

  void attach(Engine engine) {
    if (!supported || _engine == engine) return;
    detach();
    _engine = engine;
    engine.setBackground(!_onScreen);
    engine.onMail = () {
      if (!_onScreen) unawaited(system.invokeMethod<void>('hold'));
    };
    _subs
      ..add(engine.incoming.listen((m) => unawaited(_announce(m))))
      ..add(engine.changes.listen((_) => _clearRead()));
    _clearRead();
  }

  void detach() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _engine = null;
  }

  Future<void> _announce(Message m) async {
    final id = m.chat;
    final chat = _engine?.chat(id);
    // Nobody can see the chats behind the lock.
    final seen = _onScreen && !lock.closed;
    if (!on || seen || chat == null || chat.unread == 0) return;
    _posted.add(id);
    await system.invokeMethod<void>('post', {
      'id': id,
      'title': chat.title,
      'text': m.kind == 'note'
          ? m.body
          : chat.unread == 1
          ? 'New message'
          : '${chat.unread} new messages',
    });
  }

  /// Notifications go once there is nothing left to read, also when messages
  /// were deleted or disappeared.
  void _clearRead() {
    for (final id in _posted.toList()) {
      if ((_engine?.chat(id)?.unread ?? 0) > 0) continue;
      _posted.remove(id);
      unawaited(system.invokeMethod<void>('cancel', id));
    }
  }

  void onLifecycle(AppLifecycleState state) {
    _engine?.setBackground(state != AppLifecycleState.resumed);
    if (state == AppLifecycleState.resumed && supported) unawaited(refresh());
  }

  Future<void> refresh() => _update('status');
  Future<void> enable() => _update('enable');
  Future<void> disable() => _update('disable');
  Future<void> openBatterySettings() => system.invokeMethod<void>('battery');
  Future<void> openNoticeSettings() => system.invokeMethod<void>('notice');
  Future<void> openAppSettings() => system.invokeMethod<void>('details');

  Future<void> _update(String method) async {
    final s = await system.invokeMapMethod<String, bool>(method);
    if (s == null) return;
    on = s['on']! && s['allowed']!;
    allowed = s['allowed']!;
    unrestricted = s['unrestricted']!;
    noticed = s['noticed'] ?? false;
    notifyListeners();
  }
}
