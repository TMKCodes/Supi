import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import 'core/call_signal.dart';
import 'core/engine.dart';
import 'core/nostr.dart';
import 'line.dart';
import 'platform.dart';

final calls = Calls();

enum CallStage {
  /// Trying to reach the other phone.
  calling,

  /// The other phone rings.
  ringing,

  /// This phone rings.
  incoming,
  connecting,
  talking,

  /// The path was lost and a new one is being looked for.
  lost,
  over,
}

/// Someone on the other end of a direct connection.
class Peer {
  Peer._(this.contact, this.id, {required this.offers, this.stay});

  final String contact;

  /// Identifies this connection to both phones.
  String id;

  /// Whether this phone proposes connections and the other one answers.
  final bool offers;

  /// The other person's stay in the group call, which changes when they leave
  /// and come back.
  final String? stay;

  PeerState state = PeerState.connecting;

  Line? _line;
  bool _answered = false;
  bool _gone = false;
  Timer? _limit;

  /// Counts the searches for a new path, so that a late reply is not mistaken
  /// for the reply to the latest one.
  int _turn = 0;
  Timer? _again;

  /// Changes wait for each other, because the connection has to see them in
  /// order.
  Future<void> _work = Future.value();

  void _stopTimers() {
    _limit?.cancel();
    _again?.cancel();
  }
}

enum PeerState {
  connecting,
  on,

  /// The path was lost and a new one is being looked for.
  lost,

  /// No path was found.
  failed,
}

class Call {
  Call._(
    this.chat,
    this.name,
    this.id, {
    required this.outgoing,
    this.isGroup = false,
    this.caller,
  }) : stage = outgoing ? CallStage.calling : CallStage.incoming;

  /// The contact or the group.
  final String chat;
  final String name;

  /// In a group call, this user's own stay in it.
  final String id;
  final bool outgoing;
  final bool isGroup;

  /// Who started a group call that rings here.
  final String? caller;

  CallStage stage;

  /// By contact. A call between two people has at most one.
  final peers = <String, Peer>{};

  /// Runs from the moment the first two can hear each other.
  final _talk = Stopwatch();
  Duration get length => _talk.elapsed;

  bool muted = false;
  bool speaker = false;

  /// Why it is over, in words for the user.
  String? ending;

  CallSignal? _offer;
  Timer? _limit;
  Future<void>? _ready;
  Future<void> Function()? _letGo;
  Future<void> _closing = Future.value();

  bool get isOver => stage == CallStage.over;

  /// In a group call and no longer only ringing.
  bool get _joined => isGroup && !isOver && stage != CallStage.incoming;

  Iterable<Peer> get _live =>
      peers.values.where((p) => p.state != PeerState.failed);

  String get _kind => isGroup ? 'Group call' : 'Voice call';
}

/// Voice calls, one at a time. In a group call every phone is connected
/// directly to every other one, so there is no server and nobody in charge.
class Calls extends ChangeNotifier {
  Calls({
    Future<Line> Function()? open,
    Future<Future<void> Function()> Function()? microphone,
    bool? supported,
  }) : _open = open ?? WebRtcLine.open,
       _microphone = microphone ?? WebRtcLine.holdMicrophone,
       _android = supported ?? Platform.isAndroid;

  /// Replaced in tests, which have no microphone.
  @visibleForTesting
  void replaceSound(
    Future<Line> Function() open,
    Future<Future<void> Function()> Function() microphone,
  ) {
    _open = open;
    _microphone = microphone;
  }

  Future<Line> Function() _open;
  Future<Future<void> Function()> Function() _microphone;
  final bool _android;

  /// How long to look for a path before giving up.
  static const patience = Duration(seconds: 30);

  /// Every phone sends its sound to all others, so the work grows with each.
  static const maxPeople = 8;

  Call? current;

  /// Whether the call covers the screen or was put aside.
  bool shown = true;

  /// Group, then who is in its call, with their stay.
  final _present = <String, Map<String, String>>{};

  Engine? _engine;
  final _subs = <StreamSubscription<void>>[];
  Timer? _clear;

  bool get busy => current != null && !current!.isOver;

  /// How many others are in the call of [group], as far as this phone heard.
  int inCall(String group) => _present[group]?.length ?? 0;

  bool get _onScreen =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  Future<void> _native(String method, [Object? arg]) async {
    if (!_android) return;
    try {
      await system.invokeMethod<void>(method, arg);
    } catch (_) {
      // Ringing or a wake lock can fail without harming the call.
    }
  }

  void attach(Engine engine) {
    if (_engine == engine) return;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _engine = engine;
    _subs
      ..clear()
      ..add(engine.calls.listen(_heard))
      ..add(engine.changes.listen((_) => _checkMembers()));
  }

  /// Ends any call and stops listening, before the messenger closes.
  Future<void> detach() async {
    await hangUp();
    _clear?.cancel();
    current = null;
    for (final s in _subs) {
      await s.cancel();
    }
    _subs.clear();
    _present.clear();
    _engine = null;
  }

  // --- what the user does --------------------------------------------------

  Future<void> start(String contact) async {
    if (_engine == null || busy) return;
    final c = _begin(contact, _newId(), outgoing: true);
    // The other side stops ringing by itself. This is a little longer.
    _limit(c, _ringing, () => _finish(c, 'No answer', log: _summary(c)));
    await _propose(c, _add(c, contact, c.id, offers: true));
  }

  /// Rings everyone in the group, or joins the call that is already on.
  Future<void> startGroup(String group) async {
    if (_engine == null || busy) return;
    await _join(_begin(group, _newId(), outgoing: true, isGroup: true));
  }

  Future<void> answer() async {
    final c = current;
    if (c == null || c.stage != CallStage.incoming) return;
    unawaited(_native('ringStop'));
    _to(c, CallStage.connecting);
    c._limit?.cancel();
    if (c.isGroup) return _join(c);
    final p = _add(c, c.chat, c.id, offers: false);
    await _accept(c, p, c._offer!);
  }

  /// Also declines a call that rings and cancels one that has not begun.
  Future<void> hangUp() async {
    final c = current;
    if (c == null || c.isOver) return;
    if (c.stage == CallStage.incoming) {
      _finish(
        c,
        'Call declined',
        log: '${c._kind}, declined',
        why: 'declined',
        // A group is not told who declined.
        tell: !c.isGroup,
      );
    } else {
      _finish(c, 'Call ended', log: _summary(c));
    }
    await c._closing;
  }

  Future<void> mute() async {
    final c = current;
    if (c == null || c.isOver) return;
    c.muted = !c.muted;
    notifyListeners();
    for (final p in c.peers.values) {
      await p._line?.setMuted(c.muted);
    }
  }

  Future<void> speaker() async {
    final c = current;
    if (c == null || c.isOver) return;
    c.speaker = !c.speaker;
    notifyListeners();
    for (final p in c.peers.values) {
      await p._line?.setSpeaker(c.speaker);
    }
    // At the ear the screen turns off so that the cheek presses nothing.
    await _native('near', !c.speaker);
  }

  /// Puts the call aside to use the rest of the app, or brings it back.
  Future<void> show(bool on) async {
    if (current == null) return;
    // Chats must not appear on top of the lock screen.
    if (!on) await _native('overLock', false);
    shown = on;
    notifyListeners();
  }

  void onLifecycle(AppLifecycleState state) {
    final c = current;
    if (c?.stage == CallStage.incoming) _ring(c!);
  }

  // --- what the other phone says -------------------------------------------

  void _heard(CallSignal s) {
    if (s.group != null) return _heardInGroup(s, s.group!);
    if (s.step == CallStep.offer) return _offered(s);
    final c = current;
    if (c == null || c.isOver || c.id != s.call || c.chat != s.contact) return;
    switch (s.step) {
      case CallStep.ringing:
        if (c.stage == CallStage.calling) _to(c, CallStage.ringing);
      case CallStep.end:
        final (String ending, String log) = switch (c.stage) {
          CallStage.incoming => ('Missed call', _missed),
          _ when s.why == 'busy' => (
            '${c.name} is in another call',
            'Voice call, busy',
          ),
          _ when s.why == 'declined' => (
            '${c.name} declined',
            'Voice call, declined',
          ),
          _ => ('Call ended', _summary(c)),
        };
        _finish(
          c,
          ending,
          log: log,
          missedFrom: c.stage == CallStage.incoming ? c.chat : null,
          tell: false,
        );
      default:
        _heardPeer(c, s);
    }
  }

  /// The steps that build and repair one connection.
  void _heardPeer(Call c, CallSignal s) {
    final p = c.peers[s.contact];
    if (p == null || p._gone || p.id != s.call) return;
    switch (s.step) {
      case CallStep.answer:
        // Without a line, there was no offer that this could answer.
        if (!p.offers || p._answered || p._line == null) return;
        p._answered = true;
        if (!c.isGroup) {
          c._limit?.cancel();
          _to(c, CallStage.connecting);
        }
        _watch(c, p);
        unawaited(_guard(c, p, () => p._line!.accept(s.sdp!, s.key!)));
      case CallStep.move:
        if (p.offers) return;
        unawaited(
          _guard(c, p, () async {
            final sdp = await p._line?.follow(s.sdp!);
            if (sdp == null || p._gone) return;
            await _say(c, p, CallStep.moved, sdp: sdp, turn: s.turn);
          }),
        );
      case CallStep.moved:
        if (!p.offers) return;
        unawaited(
          _guard(c, p, () async {
            if (s.turn == p._turn) await p._line?.settle(s.sdp!);
          }),
        );
      default:
    }
  }

  static const _missed = 'Missed voice call';

  void _offered(CallSignal s) {
    final c = current;
    if (c != null && !c.isOver) {
      if (c.id == s.call) return;
      final bothCalling =
          c.chat == s.contact &&
          c.outgoing &&
          (c.stage == CallStage.calling || c.stage == CallStage.ringing);
      if (!bothCalling) {
        _log(s.contact, _missed, missedFrom: s.contact);
        _send(CallSignal(s.contact, s.call, CallStep.end, why: 'busy'));
        return;
      }
      // Both called each other. Both phones pick the same one of the two calls.
      if (_engine!.me.compareTo(s.contact) < 0) return;
      _finish(c, '', tell: false, quiet: true);
      _begin(s.contact, s.call, outgoing: false)._offer = s;
      unawaited(answer());
      return;
    }
    final next = _begin(s.contact, s.call, outgoing: false).._offer = s;
    _ring(next);
    _send(CallSignal(s.contact, s.call, CallStep.ringing));
    _limit(next, Engine.callLife, () {
      _finish(
        next,
        'Missed call',
        log: _missed,
        missedFrom: s.contact,
        tell: false,
      );
    });
  }

  // --- group calls ---------------------------------------------------------

  Future<void> _join(Call c) async {
    final on = inCall(c.chat) > 0;
    // Opened before anyone is told, in case it is not allowed.
    try {
      await _engage(c);
    } on NoMicrophone {
      return _noMicrophone(c);
    } catch (_) {
      return _fail(c);
    }
    if (c.isOver) return;
    // Only a start rings. Someone who left without a word leaves a call behind
    // that nobody replies from.
    _limit(c, on ? const Duration(seconds: 20) : _ringing, () {
      if (c._live.isNotEmpty) return;
      _present.remove(c.chat);
      on
          ? _finish(c, 'Nobody is in this call any more')
          : _finish(c, 'No answer', log: _summary(c));
    });
    _tellAll(c, on ? CallStep.join : CallStep.start);
  }

  void _heardInGroup(CallSignal s, String group) {
    final c = current;
    final inIt = c != null && c.chat == group && c._joined;
    final there = _present.putIfAbsent(group, () => {});
    switch (s.step) {
      case CallStep.start || CallStep.join || CallStep.here:
        there[s.contact] = s.call;
        if (inIt) {
          _meet(c, s);
        } else if (s.step == CallStep.start) {
          _groupRings(s, group);
        }
      case CallStep.full:
        if (inIt && c.stage != CallStage.talking) {
          _finish(c, 'This call is full. $maxPeople people fit in');
        }
      case CallStep.end:
        if (there[s.contact] != s.call) break;
        there.remove(s.contact);
        if (inIt) {
          final p = c.peers[s.contact];
          if (p != null && p.stay == s.call) _drop(c, p);
        } else if (there.isEmpty &&
            c != null &&
            c.chat == group &&
            c.stage == CallStage.incoming) {
          _missGroup(c);
        }
      case CallStep.offer:
        final stay = there[s.contact];
        // The one with the smaller identity makes the offers.
        if (!inIt || stay == null || _engine!.me.compareTo(s.contact) < 0) {
          break;
        }
        var p = c.peers[s.contact];
        if (p == null ||
            p.stay != stay ||
            p._line != null ||
            p.state == PeerState.failed) {
          if (p == null && c._live.length >= maxPeople - 1) break;
          p = _add(c, s.contact, s.call, offers: false, stay: stay);
        }
        p.id = s.call;
        unawaited(_accept(c, p, s));
      default:
        if (inIt) _heardPeer(c, s);
    }
    if (there.isEmpty) _present.remove(group);
    notifyListeners();
  }

  /// Someone else is in the call that this phone is in.
  void _meet(Call c, CallSignal s) {
    final known = c.peers[s.contact];
    final same = known != null && known.stay == s.call;
    if (!same &&
        c._live.where((p) => p.contact != s.contact).length >= maxPeople - 1) {
      _send(CallSignal(s.contact, c.id, CallStep.full, group: c.chat));
      return;
    }
    if (s.step != CallStep.here) {
      _send(CallSignal(s.contact, c.id, CallStep.here, group: c.chat));
    }
    if (same) return;
    final offers = _engine!.me.compareTo(s.contact) < 0;
    final p = _add(c, s.contact, _newId(), offers: offers, stay: s.call);
    _watch(c, p);
    if (offers) unawaited(_propose(c, p));
  }

  void _groupRings(CallSignal s, String group) {
    final engine = _engine!;
    final from = engine.nameOf(s.contact, inGroup: engine.group(group));
    if (busy) {
      if (current!.chat != group) {
        _log(group, 'Missed group call from $from', missedFrom: s.contact);
      }
      return;
    }
    final c = _begin(
      group,
      _newId(),
      outgoing: false,
      isGroup: true,
      caller: s.contact,
    );
    _ring(c);
    _limit(c, Engine.callLife, () => _missGroup(c));
  }

  void _missGroup(Call c) => _finish(
    c,
    'Missed call',
    log: 'Missed group call from ${callerName(c)}',
    missedFrom: c.caller,
    tell: false,
  );

  String callerName(Call c) =>
      _engine!.nameOf(c.caller!, inGroup: _engine!.group(c.chat));

  void _tellAll(Call c, CallStep step) {
    final members = _engine!.group(c.chat)?.members.keys ?? const [];
    for (final m in members) {
      if (m == _engine!.me) continue;
      _send(
        CallSignal(
          m,
          c.id,
          step,
          group: c.chat,
          at: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
  }

  /// Someone removed from the group must not go on listening.
  void _checkMembers() {
    final c = current;
    if (c == null || !c.isGroup || c.isOver) return;
    final g = _engine?.group(c.chat);
    if (g == null || !g.active) {
      _finish(c, 'You are no longer in this group');
      return;
    }
    for (final p in c.peers.values.toList()) {
      if (g.members.containsKey(p.contact)) continue;
      _present[c.chat]?.remove(p.contact);
      _drop(c, p);
    }
  }

  // --- one connection ------------------------------------------------------

  Peer _add(
    Call c,
    String contact,
    String id, {
    required bool offers,
    String? stay,
  }) {
    final old = c.peers[contact];
    if (old != null) _close(c, old);
    final p = Peer._(contact, id, offers: offers, stay: stay);
    c.peers[contact] = p;
    notifyListeners();
    return p;
  }

  Future<void> _propose(Call c, Peer p) => _guard(c, p, () async {
    final line = await _connect(c, p);
    if (line == null) return;
    final sdp = await line.offer();
    if (p._gone) return;
    await _say(c, p, CallStep.offer, sdp: sdp, key: line.key);
  });

  Future<void> _accept(Call c, Peer p, CallSignal offer) {
    _watch(c, p);
    return _guard(c, p, () async {
      final line = await _connect(c, p);
      if (line == null) return;
      final sdp = await line.answer(offer.sdp!, offer.key!);
      if (p._gone) return;
      await _say(c, p, CallStep.answer, sdp: sdp, key: line.key);
    });
  }

  Future<Line?> _connect(Call c, Peer p) async {
    await _engage(c);
    if (p._gone) return null;
    final line = await _open();
    if (p._gone) {
      await line.close();
      return null;
    }
    p._line = line;
    line.onPath = (ok) => _path(c, p, ok);
    if (c.muted) await line.setMuted(true);
    await line.setSpeaker(c.speaker);
    return line;
  }

  void _path(Call c, Peer p, bool ok) {
    if (p._gone || p.state == PeerState.failed) return;
    if (ok) {
      p._stopTimers();
      p.state = PeerState.on;
      c._talk.start();
      _to(c, CallStage.talking);
    } else if (p.state == PeerState.on) {
      p.state = PeerState.lost;
      // The others in a group call can still be heard.
      _to(c, c.isGroup ? c.stage : CallStage.lost);
      _watch(c, p);
      // The way to the relays has probably changed too.
      _engine?.wake();
      if (p.offers) _search(c, p);
    }
  }

  /// Repeated, because the new network is often not ready the first time.
  void _search(Call c, Peer p) {
    if (p._gone || p.state != PeerState.lost) return;
    p._again?.cancel();
    p._again = Timer(const Duration(seconds: 8), () => _search(c, p));
    unawaited(
      _guard(c, p, () async {
        if (p.state != PeerState.lost) return;
        final sdp = await p._line!.move();
        if (p._gone) return;
        await _say(c, p, CallStep.move, sdp: sdp, turn: ++p._turn);
      }),
    );
  }

  /// Gives up on [p] unless a path is found in time.
  void _watch(Call c, Peer p) {
    p._limit?.cancel();
    p._limit = Timer(patience, () {
      if (!p._gone) _lose(c, p);
    });
  }

  void _lose(Call c, Peer p) {
    if (!c.isGroup) return _fail(c);
    if (p.state == PeerState.connecting) {
      p.state = PeerState.failed;
      p._stopTimers();
      _closeLine(c, p);
      notifyListeners();
      _checkEmpty(c);
    } else {
      // Went silent without saying goodbye.
      _present[c.chat]?.remove(p.contact);
      _drop(c, p);
    }
  }

  void _drop(Call c, Peer p) {
    _close(c, p);
    if (c.peers[p.contact] == p) c.peers.remove(p.contact);
    notifyListeners();
    _checkEmpty(c);
  }

  void _close(Call c, Peer p) {
    p._gone = true;
    p._stopTimers();
    _closeLine(c, p);
  }

  void _closeLine(Call c, Peer p) {
    final done = p._work = p._work.then((_) async {
      final line = p._line;
      p._line = null;
      await line?.close();
    });
    c._closing = Future.wait([c._closing, done]);
  }

  void _checkEmpty(Call c) {
    if (c.isOver || c._live.isNotEmpty) return;
    // While it still rings elsewhere, someone else can join.
    if (!c._talk.isRunning && (c._limit?.isActive ?? false)) return;
    c._talk.isRunning
        ? _finish(c, 'Everyone has left', log: _summary(c))
        : _fail(c);
  }

  Future<void> _say(
    Call c,
    Peer p,
    CallStep step, {
    String? sdp,
    Uint8List? key,
    int turn = 0,
  }) => _engine!.sendCall(
    CallSignal(
      p.contact,
      p.id,
      step,
      sdp: sdp,
      key: key,
      turn: turn,
      group: c.isGroup ? c.chat : null,
      at: DateTime.now().millisecondsSinceEpoch,
    ),
  );

  /// Runs one change of the connection after the ones before it.
  Future<void> _guard(Call c, Peer p, Future<void> Function() work) =>
      p._work = p._work.then((_) async {
        if (p._gone || p.state == PeerState.failed) return;
        try {
          await work();
        } on NoMicrophone {
          _noMicrophone(c);
        } catch (_) {
          if (!p._gone) _lose(c, p);
        }
      });

  // --- one call from beginning to end --------------------------------------

  static String _newId() => toHex(randomBytes(16));

  /// How long a call that was started here waits for the first answer.
  static final _ringing = Engine.callLife + const Duration(seconds: 5);

  Call _begin(
    String chat,
    String id, {
    required bool outgoing,
    bool isGroup = false,
    String? caller,
  }) {
    _clear?.cancel();
    shown = true;
    final c = current = Call._(
      chat,
      isGroup ? _engine!.group(chat)!.name : _engine!.nameOf(chat),
      id,
      outgoing: outgoing,
      isGroup: isGroup,
      caller: caller,
    );
    // Not while hidden: nothing would be drawn, and an old page could be the
    // first thing seen on top of the lock screen.
    WidgetsBinding.instance.scheduleForcedFrame();
    notifyListeners();
    return c;
  }

  void _ring(Call c) => unawaited(
    _native('ring', {
      'id': c.chat,
      'title': c.name,
      'text': c.isGroup
          ? 'Group call from ${callerName(c)}'
          : 'Incoming voice call',
      'post': !_onScreen,
    }),
  );

  void _to(Call c, CallStage s) {
    if (c.isOver) return;
    c.stage = s;
    notifyListeners();
  }

  void _limit(Call c, Duration after, void Function() then) {
    c._limit?.cancel();
    c._limit = Timer(after, () => c.isOver ? null : then());
  }

  /// Opens the microphone and prepares the phone, once in a call.
  Future<void> _engage(Call c) => c._ready ??= () async {
    // Asked for first, because the sound system looks for headsets only once.
    await _native('headset');
    if (c.isOver) return;
    final letGo = await _microphone();
    if (c.isOver) return letGo();
    c._letGo = letGo;
    await _native('callOn', c.name);
    await _native('near', !c.speaker);
  }();

  void _noMicrophone(Call c) => _finish(
    c,
    'Supi needs the microphone. Allow it in your phone settings',
    log: '${c._kind}, no microphone access',
  );

  void _fail(Call c) => c._talk.isRunning
      ? _finish(c, 'Connection lost', log: _summary(c))
      : _finish(
          c,
          'The phones could not reach each other',
          log: '${c._kind}, could not connect',
        );

  void _send(CallSignal s) =>
      unawaited(_engine!.sendCall(s).catchError((Object _) {}));

  void _log(String chat, String text, {String? missedFrom}) => unawaited(
    _engine!
        .logCall(chat, text, missedFrom: missedFrom)
        .catchError((Object _) {}),
  );

  static String _summary(Call c) {
    if (!c._talk.isRunning) {
      return c.outgoing ? '${c._kind}, no answer' : c._kind;
    }
    final s = max(1, c.length.inSeconds);
    return '${c._kind}, ${s < 60 ? '$s s' : '${s ~/ 60} min ${s % 60} s'}';
  }

  void _finish(
    Call c,
    String ending, {
    String? log,
    String? missedFrom,
    bool tell = true,
    bool quiet = false,
    String? why,
  }) {
    if (c.isOver) return;
    c._limit?.cancel();
    c._talk.stop();
    c.stage = CallStage.over;
    c.ending = ending;
    if (log != null) _log(c.chat, log, missedFrom: missedFrom);
    if (tell && c.isGroup) {
      _tellAll(c, CallStep.end);
    } else if (tell) {
      _send(CallSignal(c.chat, c.id, CallStep.end, why: why));
    }
    unawaited(_native('ringStop'));
    for (final p in c.peers.values) {
      _close(c, p);
    }
    c._closing = c._closing.then((_) async {
      final letGo = c._letGo;
      c._letGo = null;
      await letGo?.call();
    });
    if (quiet) return;
    // Also locks the phone again, while the screen still shows only the call.
    unawaited(_native('callOff'));
    _clear = Timer(const Duration(milliseconds: 2500), () {
      if (current == c) current = null;
      notifyListeners();
    });
    notifyListeners();
  }
}
