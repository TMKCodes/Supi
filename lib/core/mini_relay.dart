import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'forwarder.dart';
import 'nostr.dart';

/// A small relay that anyone can host. It only accepts sealed messages, and
/// only hands a mailbox to whoever proves they hold its key.
class MiniRelay {
  MiniRelay._(this._server, this._db, this.requireAuth, this.forwarder);

  static const _maxMessage = 131072;
  static const _maxPerMailbox = 5000;

  static Future<MiniRelay> start({
    Object address = '127.0.0.1',
    int port = 0,
    String path = ':memory:',
    bool requireAuth = true,
    int? forwardPort,
  }) async {
    final db = path == ':memory:' ? sqlite3.openInMemory() : sqlite3.open(path);
    db.execute('''
      PRAGMA journal_mode = WAL;
      CREATE TABLE IF NOT EXISTS events(
        id TEXT PRIMARY KEY, mailbox TEXT NOT NULL, created INTEGER NOT NULL,
        expires INTEGER NOT NULL, json TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS events_mailbox ON events(mailbox, created);
      CREATE INDEX IF NOT EXISTS events_expires ON events(expires);
    ''');
    final forwarder = forwardPort == null
        ? null
        : await Forwarder.start(address: address, port: forwardPort);
    final server = await HttpServer.bind(address, port);
    final relay = MiniRelay._(server, db, requireAuth, forwarder);
    server.listen(relay._onRequest);
    return relay;
  }

  final HttpServer _server;
  final Database _db;
  final bool requireAuth;

  /// Passes on calls that find no direct path, if this relay does that.
  final Forwarder? forwarder;
  final _clients = <_Client>{};

  int get port => _server.port;
  String get url => 'ws://127.0.0.1:$port';

  /// Everything the operator of this relay can see. Used by tests to check that
  /// nothing sensitive is in it.
  List<String> dump() => [
    for (final r in _db.select('SELECT json FROM events')) r['json'] as String,
  ];

  /// Throws away what it holds, for tests.
  void forget() => _db.execute('DELETE FROM events');

  Future<void> _onRequest(HttpRequest req) async {
    if (!WebSocketTransformer.isUpgradeRequest(req)) {
      req.response.headers.contentType = ContentType(
        'application',
        'nostr+json',
      );
      req.response.write(
        jsonEncode({
          'name': 'burrow relay',
          'supported_nips': [1, 11, 40, 42, 44, 59],
          'limitation': {
            'max_message_length': _maxMessage,
            'auth_required': false,
          },
        }),
      );
      return req.response.close();
    }
    final ws = await WebSocketTransformer.upgrade(req);
    ws.pingInterval = const Duration(seconds: 30);
    final c = _Client(ws);
    _clients.add(c);
    // First, so that a phone knows once it has heard anything at all.
    if (forwarder != null) c.send(['FORWARD']);
    c.send(['AUTH', c.challenge]);
    ws.listen(
      (m) {
        try {
          _onMessage(c, m);
        } catch (_) {
          c.send(['NOTICE', 'invalid message']);
        }
      },
      onDone: () => _clients.remove(c),
      onError: (_) => _clients.remove(c),
      cancelOnError: true,
    );
  }

  int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  void _onMessage(_Client c, Object? raw) {
    if (raw is! String || raw.length > _maxMessage) {
      return c.send(['NOTICE', 'message too large']);
    }
    final m = jsonDecode(raw) as List;
    switch (m[0]) {
      case 'EVENT':
        final e = NostrEvent.fromJson(m[1] as Map<String, dynamic>);
        final problem = _store(e);
        c.send(['OK', e.id, problem == null, problem ?? '']);
        if (problem == null) _fanOut(e);
      case 'AUTH':
        final e = NostrEvent.fromJson(m[1] as Map<String, dynamic>);
        final ok =
            e.kind == authKind &&
            e.tag('challenge') == c.challenge &&
            (e.createdAt - _now).abs() < 600 &&
            e.signatureIsValid;
        if (ok) c.authed.add(e.pubkey);
        c.send(['OK', e.id, ok, ok ? '' : 'invalid: authentication failed']);
      case 'REQ':
        _query(c, m[1] as String, m[2] as Map<String, dynamic>);
      case 'FORWARD' when forwarder != null:
        final (user, password) = forwarder!.newUser();
        c.send(['FORWARD', forwarder!.port, user, password]);
      case 'CLOSE':
        c.subs.remove(m[1]);
    }
  }

  String? _store(NostrEvent e) {
    final mailbox = e.tag('p');
    if (e.kind != giftWrapKind || mailbox == null || !isKeyHex(mailbox)) {
      return 'blocked: only sealed messages are accepted';
    }
    if (!e.signatureIsValid) return 'invalid: bad signature';
    if (e.createdAt > _now + 900) return 'invalid: created in the future';
    _db.execute('DELETE FROM events WHERE expires < ?', [_now]);
    final count =
        _db.select('SELECT count(*) n FROM events WHERE mailbox = ?', [
              mailbox,
            ]).first['n']
            as int;
    if (count >= _maxPerMailbox) return 'rate-limited: mailbox is full';
    final latest = _now + relayRetention.inSeconds;
    final asked = int.tryParse(e.tag('expiration') ?? '') ?? latest;
    if (asked < _now) return 'invalid: expired';
    _db.execute('INSERT OR IGNORE INTO events VALUES(?,?,?,?,?)', [
      e.id,
      mailbox,
      e.createdAt,
      asked < latest ? asked : latest,
      jsonEncode(e.toJson()),
    ]);
    return null;
  }

  void _query(_Client c, String sub, Map<String, dynamic> f) {
    final boxes = [for (final p in f['#p'] as List? ?? []) p as String];
    if (boxes.isEmpty || boxes.length > 2000 || c.subs.length > 20) {
      return c.send(['CLOSED', sub, 'invalid: ask for specific mailboxes']);
    }
    if (requireAuth && !boxes.every(c.authed.contains)) {
      return c.send(['CLOSED', sub, 'auth-required: prove mailbox ownership']);
    }
    c.subs[sub] = boxes.toSet();
    final limit = (f['limit'] as int? ?? 500).clamp(0, 500);
    final rows = _db.select(
      'SELECT json FROM events WHERE mailbox IN (${List.filled(boxes.length, '?').join(',')}) '
      'AND created >= ? AND created <= ? AND expires >= ? ORDER BY created DESC LIMIT ?',
      [...boxes, f['since'] ?? 0, f['until'] ?? _now + 900, _now, limit],
    );
    for (final r in rows) {
      c.sendRaw('["EVENT",${jsonEncode(sub)},${r['json']}]');
    }
    c.send(['EOSE', sub]);
  }

  void _fanOut(NostrEvent e) {
    for (final c in _clients) {
      for (final s in c.subs.entries) {
        if (s.value.contains(e.tag('p'))) {
          c.send(['EVENT', s.key, e.toJson()]);
        }
      }
    }
  }

  Future<void> stop() async {
    for (final c in _clients.toList()) {
      await c.ws.close();
    }
    forwarder?.stop();
    await _server.close(force: true);
    _db.close();
  }
}

class _Client {
  _Client(this.ws);

  final WebSocket ws;
  final challenge = toHex(randomBytes(16));
  final authed = <String>{};
  final subs = <String, Set<String>>{};

  void send(Object m) => sendRaw(jsonEncode(m));

  /// The other side can disconnect at any moment.
  void sendRaw(String m) {
    try {
      ws.add(m);
    } on StateError {
      // Closed underneath us, which the state of the socket shows only later.
    }
  }
}
