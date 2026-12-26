import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import 'core/engine.dart';
import 'core/store.dart';
import 'platform.dart';

final lock = AppLock();

/// Decides when a Supi with a passphrase locks. That forgets the key to
/// everything people wrote, see safe.dart. Messages and calls still arrive.
class AppLock extends ChangeNotifier {
  AppLock({bool? supported})
    : supported = supported ?? (Platform.isAndroid || onDesktop);

  /// Android and computers so far. Tests change it.
  bool supported;

  /// How long the user may be away. Null locks only when Supi or the phone
  /// starts again.
  Duration? after = usual;

  /// Hides the pages while away, and until it is known for how long.
  bool _covered = false;

  bool _due = false;
  AppLifecycleState? _state;
  Engine? _engine;

  /// A computer stays on and in view when its user walks away, so there it
  /// counts how long nobody did anything in Supi.
  final _idle = Idle();
  Timer? _watch;

  static const usual = Duration(minutes: 5);

  bool get on => _engine?.safe.hasPassphrase ?? false;
  bool get locked => _engine?.safe.locked ?? false;

  /// Whether nobody can see the chats.
  bool get closed => locked || _covered;

  void attach(Engine? e) {
    _engine = e;
    final s = e?.db.get('lockAfter');
    after = s == null
        ? usual
        : s == 'never'
        ? null
        : Duration(seconds: int.parse(s));
    _covered = _due = false;
    _watch?.cancel();
    _idle.reset();
    if (onDesktop && e != null) {
      _watch = Timer.periodic(const Duration(seconds: 5), (_) => _check());
    }
    notifyListeners();
  }

  void _check() {
    if (on && !locked && after != null && _idle.over(after!)) now();
  }

  /// The user did something. Too late, if the computer slept until now.
  void active() {
    if (!onDesktop) return;
    _check();
    _idle.reset();
  }

  void setAfter(Duration? d) {
    after = d;
    _engine!.db.put('lockAfter', d == null ? 'never' : '${d.inSeconds}');
    notifyListeners();
  }

  void onLifecycle(AppLifecycleState state) {
    final before = _state;
    _state = state;
    if (!on || onDesktop) return;
    if (state == AppLifecycleState.resumed) {
      if (_covered) unawaited(_back());
    } else if (state == AppLifecycleState.hidden &&
        before != AppLifecycleState.paused) {
      // Leaving. Coming back passes through "hidden" too, but from "paused".
      // Left again before it was known for how long: the phone only remembers
      // the latest time, so there is no telling any more.
      if (_covered) _due = true;
      _covered = true;
      if (after != null && !locked) {
        // The phone's own alarm, as this app may sleep by then.
        unawaited(system.invokeMethod<void>('leave', after!.inMilliseconds));
      }
      notifyListeners();
    }
  }

  Future<void> _back() async {
    var late = _due;
    try {
      // Android's clock runs while the phone sleeps, and changing the time in
      // the settings does not fool it.
      if (after != null) {
        late = (await system.invokeMethod<bool>('back') ?? true) || late;
      }
    } catch (_) {
      // Not knowing means locking.
      late = true;
    }
    if (_state != AppLifecycleState.resumed) {
      if (late) now();
      return;
    }
    _covered = _due = false;
    late ? now() : notifyListeners();
  }

  void now() {
    if (!on) return;
    _due = false;
    _engine!.lock();
    // Pictures that were drawn stay in a cache of their own.
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    unawaited(clearCache());
    notifyListeners();
  }

  Future<bool> unlock(String passphrase) async {
    if (!await _engine!.unlock(passphrase)) return false;
    _covered = false;
    notifyListeners();
    return true;
  }

  Future<void> setPassphrase(String? passphrase) async {
    await _engine!.setPassphrase(passphrase);
    notifyListeners();
  }
}

/// Time since something last happened. One of the two clocks stands still while
/// some computers sleep, and the other one can be set back by hand.
class Idle {
  Idle({Duration Function()? running, DateTime Function()? time})
    : _time = time ?? DateTime.now,
      _running = running ?? _sinceStart;

  static final _start = Stopwatch()..start();
  static Duration _sinceStart() => _start.elapsed;

  final Duration Function() _running;
  final DateTime Function() _time;
  late Duration _ran = _running();
  late DateTime _was = _time();

  void reset() {
    _ran = _running();
    _was = _time();
  }

  bool over(Duration limit) {
    final ran = _running() - _ran, passed = _time().difference(_was);
    return ran >= limit ||
        passed >= limit ||
        passed < ran - const Duration(minutes: 1);
  }
}
