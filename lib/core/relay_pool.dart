import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'forwarder.dart';
import 'nostr.dart';

/// Relays run by independent operators. Each new profile picks a few at random
/// and the user can replace them.
const publicRelays = [
  'wss://relay.damus.io',
  'wss://nos.lol',
  'wss://relay.primal.net',
  'wss://nostr.mom',
  'wss://offchain.pub',
];

/// Accepts wss:// anywhere, and ws:// only on this machine or a private network.
String? normalizeRelay(String input) {
  final u = Uri.tryParse(input.trim());
  if (u == null || u.host.isEmpty || u.userInfo.isNotEmpty) return null;
  final private = RegExp(
    r'^(localhost|127\.\d+\.\d+\.\d+|10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+|172\.(1[6-9]|2\d|3[01])\.\d+\.\d+)$',
  ).hasMatch(u.host);
  if (u.scheme != 'wss' && !(u.scheme == 'ws' && private)) return null;
  final path = u.path == '/' ? '' : u.path;
  return '${u.scheme}://${u.host.toLowerCase()}${u.hasPort ? ':${u.port}' : ''}$path';
}

typedef BatchHandler = Future<void> Function(
  String relay,
  List<NostrEvent> events,
);

class RelayPool {
  RelayPool({
    required this.onEvents,
    required this.sinceFor,
    required this.onSynced,
    required this.onStatus,
  });

  /// How long a connection may be silent before [wake] doubts it.
  static Duration probeAfter = const Duration(seconds: 20);

  final BatchHandler onEvents;

  /// Unix seconds from which to ask a relay for stored events.
  final int Function(String relay) sinceFor;

  /// Called once everything stored before [unixSeconds] has been processed.
  final void Function(String relay, int unixSeconds) onSynced;
  final void Function() onStatus;

  final _conns = <String, _Conn>{};
  List<String> _home = const [];
  Map<String, NostrKey> _mailboxes = const {};
  bool _closed = false;

  bool isConnected(String relay) => _conns[relay]?.ready ?? false;

  /// Listen on [home] relays for mail addressed to [mailboxes].
  void listen(List<String> home, List<NostrKey> mailboxes) {
    if (_closed) return;
    _home = home;
    _mailboxes = {for (final m in mailboxes) m.pub: m};
    for (final url in home) {
      final existing = _conns[url];
      if (existing == null) {
        _conn(url);
      } else {
        existing.subscribe();
      }
    }
    for (final url in _conns.keys.toList()) {
      if (!home.contains(url)) _conns[url]!.unsubscribe();
    }
  }

  /// Reconnect now where needed, and find out whether the other connections
  /// survived while the phone slept.
  void wake() {
    for (final c in _conns.values) {
      c.retryNow();
      c.probe();
    }
  }

  /// Fewer signs of life while nobody is looking, to save the battery.
  bool get background => _background;
  bool _background = false;
  set background(bool on) {
    _background = on;
    for (final c in _conns.values) {
      c.setPing();
    }
  }

  /// Completes true as soon as one relay stores the event. The remaining relays
  /// still receive it.
  Future<bool> publish(
    List<String> relays,
    NostrEvent e, {
    Duration patience = _Conn.patience,
  }) {
    if (relays.isEmpty || _closed) return Future.value(false);
    final done = Completer<bool>();
    var left = relays.length;
    for (final url in relays) {
      _conn(url).publish(e, patience).then((ok) {
        left--;
        if (!done.isCompleted && (ok || left == 0)) done.complete(ok);
      });
    }
    return done.future;
  }

  /// Everything [relay] has stored for a one-time mailbox. Null when it could
  /// not be asked.
  Future<List<NostrEvent>?> collect(String relay, NostrKey box) =>
      _closed ? Future.value() : _conn(relay).collect(box);

  /// A way for a call through the first of [relays] that offers one. Does not
  /// hold up the call for long.
  Future<Forward?> forward(List<String> relays) async {
    if (_closed) return null;
    final all = [for (final r in relays) _conn(r).forward()];
    final end = Future<Forward?>.delayed(const Duration(milliseconds: 1500));
    for (final f in all) {
      final got = await Future.any([f, end]);
      if (got != null) return got;
    }
    return null;
  }

  /// Why this relay last refused something, if it did. Written by the relay.
  String? refusal(String relay) => _conns[relay]?.refusal;

  _Conn _conn(String url) =>
      _conns.putIfAbsent(url, () => _Conn(this, url)..start());

  Future<void> close() async {
    _closed = true;
    await Future.wait(_conns.values.map((c) => c.close()));
    _conns.clear();
  }
}

class _Conn {
  _Conn(this.pool, this.url);

  static const _pageSize = 400;

  /// How long a relay may take to confirm an event.
  static const patience = Duration(seconds: 10);

  final RelayPool pool;
  final String url;
  WebSocket? _ws;
  bool ready = false;
  bool _closed = false;
  int _failures = 0;
  int _generation = 0;
  Timer? _retry;
  Completer<void> _opened = Completer();

  String? _challenge;

  /// Whether this relay passes on calls. Known once it has said anything.
  bool _forwards = false;
  Completer<void> _spoke = Completer();
  final _askedForward = <Completer<List<dynamic>>>[];
  final _authed = <String>{};
  final _oks = <String, Completer<(bool, String)>>{};

  String? refusal;
  final _collects = <String, _Collect>{};

  String? _sub;
  bool _live = false;
  int _since = 0;
  int _askedAt = 0;
  int? _until;
  List<NostrEvent> _page = [];
  List<NostrEvent> _backlog = [];
  Future<void> _work = Future.value();

  void start() => unawaited(_open());

  Future<void> _open() async {
    if (_closed) return;
    final gen = ++_generation;
    try {
      final ws = await WebSocket.connect(
        url,
        // Do not announce the app or the Dart version to the relay.
        customClient: HttpClient()
          ..userAgent = null
          ..connectionTimeout = const Duration(seconds: 10),
      ).timeout(const Duration(seconds: 15));
      if (_closed || gen != _generation) {
        unawaited(ws.close());
        return;
      }
      _ws = ws;
      setPing();
      _heard.reset();
      _heard.start();
      ready = true;
      _failures = 0;
      _opened.complete();
      ws.listen(
        (m) {
          try {
            _onMessage(m);
          } catch (_) {
            // Relays are untrusted. Ignore anything malformed.
          }
        },
        onDone: () => _lost(gen),
        onError: (_) => _lost(gen),
        cancelOnError: true,
      );
      subscribe();
      pool.onStatus();
    } catch (_) {
      _lost(gen);
    }
  }

  void _lost(int gen) {
    if (gen != _generation) return;
    _generation++;
    _ws = null;
    _sub = null;
    _live = false;
    _challenge = null;
    _authed.clear();
    _forwards = false;
    if (_spoke.isCompleted) _spoke = Completer();
    if (ready) _opened = Completer();
    ready = false;
    for (final c in _oks.values.toList()) {
      if (!c.isCompleted) c.complete((false, 'connection lost'));
    }
    _oks.clear();
    for (final c in _collects.values.toList()) {
      c.finish(null);
    }
    _collects.clear();
    if (_closed) return;
    final secs = min(300, 1 << min(_failures++, 9));
    _retry?.cancel();
    _retry = Timer(
      Duration(milliseconds: secs * 1000 + Random().nextInt(1000)),
      _open,
    );
    pool.onStatus();
  }

  void setPing() => _ws?.pingInterval = pool.background
      ? const Duration(minutes: 4)
      : const Duration(seconds: 25);

  final _heard = Stopwatch();
  Timer? _probe;

  /// Asks for something that does not exist. Any answer proves the connection.
  void probe() {
    if (!ready || _closed || (_probe?.isActive ?? false)) return;
    if (_heard.elapsed < RelayPool.probeAfter) return;
    final gen = _generation;
    var answered = false;
    _onHeard = () => answered = true;
    _send([
      'REQ',
      'probe',
      {
        'ids': ['0' * 64],
        'limit': 1,
      },
    ]);
    _probe = Timer(const Duration(seconds: 8), () {
      _onHeard = null;
      if (answered) {
        _send(['CLOSE', 'probe']);
      } else if (gen == _generation) {
        final ws = _ws;
        _lost(gen);
        retryNow();
        unawaited(ws?.close());
      }
    });
  }

  void Function()? _onHeard;

  void retryNow() {
    if (ready || _closed) return;
    _failures = 0;
    _retry?.cancel();
    start();
  }

  void _send(Object message) => _ws?.add(jsonEncode(message));

  void subscribe() {
    if (!ready || !pool._home.contains(url)) return;
    unsubscribe();
    if (pool._mailboxes.isEmpty) return;
    _since = pool.sinceFor(url);
    _until = null;
    _backlog = [];
    _askedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    _request();
  }

  void _request() {
    _sub = toHex(randomBytes(8));
    _live = false;
    _page = [];
    _send([
      'REQ',
      _sub,
      {
        'kinds': [giftWrapKind],
        '#p': pool._mailboxes.keys.toList(),
        'since': _since,
        'until': ?_until,
        'limit': _pageSize,
      },
    ]);
  }

  void unsubscribe() {
    if (_sub != null) _send(['CLOSE', _sub]);
    _sub = null;
  }

  void _onMessage(Object? raw) {
    _heard.reset();
    _onHeard?.call();
    if (raw is! String || raw.length > 1 << 20) return;
    final m = jsonDecode(raw) as List;
    final collect = m.length > 1 ? _collects[m[1]] : null;
    if (!_spoke.isCompleted) {
      _forwards = m[0] == 'FORWARD';
      _spoke.complete();
    }
    switch (m[0]) {
      case 'FORWARD' when m.length > 1 && _askedForward.isNotEmpty:
        _askedForward.removeAt(0).complete(m);
      case 'EVENT' when collect != null:
        final e = NostrEvent.fromJson(m[2] as Map<String, dynamic>);
        if (collect.events.length < _pageSize) collect.events.add(e);
        collect.touch();
      case 'EOSE' when collect != null:
        collect.finish(collect.events);
      case 'CLOSED' when collect != null:
        collect.needsAuth = '${m[2]}'.startsWith('auth-required');
        collect.finish(null);
      case 'EVENT' when m[1] == _sub:
        final e = NostrEvent.fromJson(m[2] as Map<String, dynamic>);
        if (_live) {
          _deliver([e]);
        } else if (_backlog.length + _page.length < 20000) {
          _page.add(e);
        }
      case 'EOSE' when m[1] == _sub:
        _onStoredEnd();
      case 'OK':
        _oks.remove(m[1])?.complete((
          m[2] == true,
          m.length > 3 ? '${m[3]}' : '',
        ));
      case 'AUTH':
        _challenge = m[1] as String;
      case 'CLOSED' when m[1] == _sub:
        _sub = null;
        if ('${m[2]}'.startsWith('auth-required')) unawaited(_authThenListen());
    }
  }

  void _onStoredEnd() {
    _backlog.addAll(_page);
    // Relays return the newest events first and cap each answer, so keep
    // asking for older pages until one comes back empty of new events.
    if (_page.isNotEmpty) {
      final oldest = _page.map((e) => e.createdAt).reduce(min);
      if (_page.length >= _pageSize ~/ 4 && oldest > _since) {
        final next = oldest == _until ? oldest - 1 : oldest;
        unsubscribe();
        _until = next;
        _request();
        return;
      }
    }
    final askedAt = _askedAt;
    final paged = _until != null;
    final all = {for (final e in _backlog) e.id: e}.values.toList();
    _backlog = [];
    _page = [];
    _deliver(all, syncedAt: askedAt);
    if (paged) {
      // Paging used an upper time bound, so open an unbounded one for new mail.
      unsubscribe();
      _until = null;
      _since = askedAt - const Duration(days: 3).inSeconds;
      _sub = toHex(randomBytes(8));
      _send([
        'REQ',
        _sub,
        {
          'kinds': [giftWrapKind],
          '#p': pool._mailboxes.keys.toList(),
          'since': _since,
        },
      ]);
    }
    _live = true;
  }

  void _deliver(List<NostrEvent> events, {int? syncedAt}) {
    _work = _work.then((_) async {
      if (_closed) return;
      try {
        if (events.isNotEmpty) await pool.onEvents(url, events);
        if (!_closed && syncedAt != null) pool.onSynced(url, syncedAt);
      } catch (_) {
        // Not marked as synced, so these are fetched again next time.
      }
    });
  }

  /// Only relays that said they pass on calls are asked.
  Future<Forward?> forward() async {
    if (!await _whenReady()) return null;
    if (!_spoke.isCompleted) {
      await _spoke.future.timeout(const Duration(seconds: 2), onTimeout: () {});
    }
    if (!_forwards) return null;
    final c = Completer<List<dynamic>>();
    _askedForward.add(c);
    _send(['FORWARD']);
    try {
      final m = await c.future.timeout(const Duration(seconds: 2));
      return Forward.fromJson({
        'host': Uri.parse(url).host,
        'port': m[1],
        'user': m[2],
        'pass': m[3],
      });
    } catch (_) {
      _askedForward.remove(c);
      return null;
    }
  }

  Future<void> _authThenListen() async {
    var progress = false;
    for (final key in pool._mailboxes.values.toList()) {
      if (!_authed.contains(key.pub) && await _auth(key)) progress = true;
    }
    // Without progress, asking again would only loop.
    if (progress) subscribe();
  }

  Future<bool> _auth(NostrKey key) async {
    final challenge = _challenge;
    if (challenge == null) return false;
    final e = authEvent(key, url, challenge);
    final (ok, _) = await _sendEvent('AUTH', e);
    if (ok) _authed.add(key.pub);
    return ok;
  }

  Future<(bool, String)> _sendEvent(
    String verb,
    NostrEvent e, [
    Duration patience = patience,
  ]) {
    final c = Completer<(bool, String)>();
    _oks[e.id] = c;
    _send([verb, e.toJson()]);
    return c.future.timeout(
      patience,
      onTimeout: () {
        _oks.remove(e.id);
        return (false, 'timeout');
      },
    );
  }

  Future<bool> _whenReady() async {
    if (ready) return true;
    try {
      await _opened.future.timeout(const Duration(seconds: 8));
      return true;
    } on TimeoutException {
      return false;
    }
  }

  Future<List<NostrEvent>?> collect(NostrKey box) async {
    if (!await _whenReady()) return null;
    var c = await _collectOnce(box);
    if (c.needsAuth && await _auth(box)) c = await _collectOnce(box);
    return c.result;
  }

  Future<_Collect> _collectOnce(NostrKey box) async {
    final sub = toHex(randomBytes(8));
    final c = _collects[sub] = _Collect();
    _send([
      'REQ',
      sub,
      {
        'kinds': [giftWrapKind],
        '#p': [box.pub],
        'limit': _pageSize,
      },
    ]);
    await c.done;
    _collects.remove(sub);
    if (!c.needsAuth) _send(['CLOSE', sub]);
    return c;
  }

  Future<bool> publish(NostrEvent e, Duration patience) async {
    if (!await _whenReady()) return false;
    var (ok, why) = await _sendEvent('EVENT', e, patience);
    if (!ok && why.startsWith('auth-required')) {
      // A throwaway key satisfies the relay without linking to a mailbox.
      if (await _auth(NostrKey.generate())) {
        (ok, why) = await _sendEvent('EVENT', e, patience);
      }
    }
    ok = ok || why.startsWith('duplicate');
    if (ok) {
      refusal = null;
    } else if (why.isNotEmpty && why != 'connection lost') {
      refusal = why.length > 120 ? why.substring(0, 120) : why;
    }
    return ok;
  }

  Future<void> close() async {
    _closed = true;
    _retry?.cancel();
    _probe?.cancel();
    final ws = _ws;
    ws?.pingInterval = null;
    _lost(_generation);
    await ws?.close();
    await _work;
  }
}

/// One request for the contents of a one-time mailbox.
class _Collect {
  _Collect() {
    touch();
  }

  final events = <NostrEvent>[];
  final _done = Completer<void>();
  List<NostrEvent>? result;
  bool needsAuth = false;
  Timer? _idle;

  Future<void> get done => _done.future;

  /// Slow connections are fine as long as something keeps arriving.
  void touch() {
    _idle?.cancel();
    _idle = Timer(const Duration(seconds: 20), () => finish(null));
  }

  void finish(List<NostrEvent>? r) {
    _idle?.cancel();
    if (_done.isCompleted) return;
    result = r;
    _done.complete();
  }
}
