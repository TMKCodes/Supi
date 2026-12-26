part of 'engine.dart';

/// A direct connection between two phones that carries text. The app provides
/// it, see wire.dart, and tests use a pretend one.
abstract class Wire {
  /// Called with true once it is open and with false when it is lost.
  void Function(bool open)? onOpen;
  void Function(String text)? onText;

  Future<String> offer();
  Future<String> answer(String offer);
  Future<void> accept(String answer);

  /// Completes when there is room for more. Throws when it is closed.
  Future<void> send(String text);
  Future<void> close();
}

class _Link {
  _Link(this.contact, this.id, {required this.mine});

  final String contact;
  final String id;

  /// Whether this phone asked for it.
  final bool mine;
  Wire? wire;
  bool open = false, gone = false;

  /// Messages wait for it a moment, so that they can go directly.
  bool holds = false;
  Timer? hold, limit, idle;
  int _n = 0;
  final oks = <int, Completer<bool>>{};
  final gets = <int, _Get>{};
  final heard = Stopwatch()..start();
  Future<void> work = Future.value();
}

class _Get {
  final events = <NostrEvent>[];
  final done = Completer<List<NostrEvent>?>();
  Timer? limit;

  void finish(List<NostrEvent>? r) {
    limit?.cancel();
    if (!done.isCompleted) done.complete(r);
  }
}

/// Direct connections to contacts. Each phone acts as a little relay for the
/// other: it takes the same sealed envelopes and confirms them once they are
/// stored, and hands out the pieces of attachments that it sent. Whatever is not
/// confirmed goes through the relays instead.
class Links {
  Links._(this._engine);

  final Engine _engine;

  /// Set by the app. Without it, everything goes through relays.
  Future<Wire> Function()? openWire;

  /// How long a message waits for a connection before it takes the relays.
  static Duration patience = const Duration(seconds: 4);

  /// How long setting one up may take in all.
  static const _limit = Duration(seconds: 20);
  static const _most = 8;
  static const _maxText = 200000;

  final _links = <String, _Link>{};

  /// After a failure: when to try again, and how often it has failed.
  final _pauses = <String, (int until, int count)>{};

  bool isOpen(String device) => _links[device]?.open ?? false;

  /// Whether any device of [account] is connected directly.
  bool reaches(String account) => _engine.devicesOf(account).any(isOpen);
  bool _holds(String contact) => _links[contact]?.holds ?? false;

  /// Both learn each other's IP address, so only people in the chat list.
  bool _may(String contact) {
    if (openWire == null || _engine._closed || !_engine.sendsDirectly) {
      return false;
    }
    final owner = _engine._ownerOf(contact);
    return _engine._epoch(contact) != null &&
        _engine.db.select(
          'SELECT 1 FROM contacts WHERE id = ? AND send_box IS NOT NULL',
          [contact],
        ).isNotEmpty &&
        (owner == _engine.me ||
            _engine.chat(owner) != null &&
                _engine.db.select(
                  'SELECT 1 FROM contacts WHERE id = ? AND hidden = 0',
                  [owner],
                ).isNotEmpty);
  }

  /// Sets up a connection to [contact] unless there is one or it cannot be.
  void reach(String contact) {
    if (_links.containsKey(contact) || _links.length >= _most) return;
    final pause = _pauses[contact];
    if (pause != null && pause.$1 > Engine._now) return;
    if (!_may(contact)) return;
    final l = _add(contact, Engine._newId(), mine: true);
    // Someone who could not be reached last time holds nothing up.
    if (pause == null) {
      l.holds = true;
      l.hold = Timer(patience, () => _release(l));
    }
    unawaited(
      _guard(l, () async {
        final sdp = await (await _wire(l)).offer();
        await _say(l, 'offer', sdp);
      }),
    );
  }

  _Link _add(String contact, String id, {required bool mine}) {
    final l = _links[contact] = _Link(contact, id, mine: mine);
    l.limit = Timer(_limit, () => _drop(l, failed: true));
    return l;
  }

  Future<Wire> _wire(_Link l) async {
    final w = await openWire!();
    if (l.gone) {
      await w.close();
      throw StateError('gone');
    }
    l.wire = w;
    w.onText = (t) {
      if (!l.gone) _heard(l, t);
    };
    w.onOpen = (open) {
      if (l.gone || open == l.open) return;
      if (!open) return _drop(l);
      l.open = true;
      l.limit?.cancel();
      _pauses.remove(l.contact);
      _busy(l);
      _release(l);
      _engine._notify();
    };
    return w;
  }

  Future<void> _guard(_Link l, Future<void> Function() work) async {
    try {
      await work();
    } catch (_) {
      _drop(l, failed: true);
    }
  }

  Future<void> _say(_Link l, String step, [String? sdp]) =>
      _signal(l.contact, l.id, step, l, sdp);

  Future<void> _signal(
    String contact,
    String id,
    String step, [
    _Link? l,
    String? sdp,
  ]) async {
    if (_engine._closed || (l?.gone ?? false)) return;
    await _engine._tx(
      () => _engine._queue(
        contact,
        {'t': 'link', 'id': id, 'step': step, 'sdp': ?sdp, 'at': Engine._now},
        ack: false,
        first: true,
      ),
    );
    _engine._pumpSoon();
  }

  /// What waited can go now, directly or not.
  void _release(_Link l) {
    l.hold?.cancel();
    l.holds = false;
    if (_engine._closed) return;
    _engine._pumpSoon();
    _engine._uploadSoon();
    _engine._collectSoon();
  }

  /// Another phone wants to connect, or replies.
  void _signalled(String contact, Json p) {
    final id = p['id'] as String, sdp = p['sdp'] as String?;
    var l = _links[contact];
    switch (p['step']) {
      case 'offer':
        if (l?.id == id) return;
        if (sdp == null ||
            !_may(contact) ||
            l == null && _links.length >= _most) {
          unawaited(_signal(contact, id, 'no').catchError((Object _) {}));
          return;
        }
        // Both asked at once. Both phones pick the same one.
        if (l != null &&
            !l.open &&
            l.mine &&
            _engine.self.compareTo(contact) < 0) {
          return;
        }
        final held = l?.holds ?? false;
        if (l != null) _drop(l, quiet: true);
        l = _add(contact, id, mine: false);
        if (held) {
          l.holds = true;
          final next = l;
          l.hold = Timer(patience, () => _release(next));
        }
        final link = l;
        unawaited(
          _guard(link, () async {
            final answer = await (await _wire(link)).answer(sdp);
            await _say(link, 'answer', answer);
          }),
        );
      case 'answer' when l != null && l.id == id && l.mine && sdp != null:
        final link = l;
        unawaited(_guard(link, () async => link.wire!.accept(sdp)));
      case 'no' when l != null && l.id == id:
        _drop(l, failed: true);
    }
  }

  // --- once connected ------------------------------------------------------

  /// Closed after a while without use, because it costs battery.
  void _busy(_Link l) {
    l.idle?.cancel();
    l.idle = Timer(
      Duration(seconds: _engine.pool.background ? 30 : 120),
      () => _drop(l),
    );
  }

  Future<void> _write(_Link l, List<Object?> m) async {
    _busy(l);
    try {
      await l.wire!.send(jsonEncode(m));
    } catch (_) {
      _drop(l);
    }
  }

  /// True once the other phone has stored [e].
  Future<bool> deliver(String contact, NostrEvent e) async {
    final l = _links[contact];
    if (l == null || !l.open || e.content.length > _maxText) return false;
    final n = l._n++;
    final c = l.oks[n] = Completer();
    final sent = Stopwatch()..start();
    unawaited(_write(l, ['EVENT', n, e.toJson()]));
    return c.future.timeout(
      const Duration(seconds: 6),
      onTimeout: () {
        l.oks.remove(n);
        // Not a sign of life since: it is dead without knowing.
        if (l.heard.elapsed >= sent.elapsed) _drop(l);
        return false;
      },
    );
  }

  /// Part [part] of an attachment that [contact] sent. Null when it could not be
  /// asked for.
  Future<List<NostrEvent>?> fetch(String contact, String msg, int part) async {
    final l = _links[contact];
    if (l == null || !l.open) return null;
    final n = l._n++;
    final g = l.gets[n] = _Get();
    _wait(g);
    unawaited(_write(l, ['GET', n, msg, part]));
    final r = await g.done.future;
    l.gets.remove(n);
    return r;
  }

  void _wait(_Get g) {
    g.limit?.cancel();
    g.limit = Timer(const Duration(seconds: 15), () => g.finish(null));
  }

  /// Like [fetch], from whichever device of [account] has it.
  Future<List<NostrEvent>?> fetchFrom(
    String account,
    String msg,
    int part,
  ) async {
    for (final d in _engine.devicesOf(account)) {
      if (await fetch(d, msg, part) case final r?) return r;
    }
    return null;
  }

  /// Tells the sender that nobody has to upload [msg] any more.
  void got(String account, String msg) {
    for (final d in _engine.devicesOf(account)) {
      final l = _links[d];
      if (l != null && l.open) unawaited(_write(l, ['GOT', msg]));
    }
  }

  void _heard(_Link l, String text) {
    l.heard.reset();
    _busy(l);
    try {
      if (text.length > _maxText * 2) return;
      final m = jsonDecode(text) as List;
      switch (m[0]) {
        case 'EVENT':
          final n = m[1] as int;
          final e = NostrEvent.fromJson(m[2] as Json);
          l.work = l.work.then((_) async {
            var ok = false;
            try {
              if (_engine._closed) return;
              await _engine._onEvents('', [e]);
              ok = !_engine._closed;
            } catch (_) {
              // Not stored, so the sender has to try another way.
            }
            if (!l.gone) await _write(l, ['OK', n, ok]);
          });
        case 'OK':
          l.oks.remove(m[1])?.complete(m[2] == true);
        case 'GET':
          unawaited(_serve(l, m[1] as int, m[2] as String, m[3] as int));
        case 'PIECE':
          final g = l.gets[m[1]];
          if (g == null || g.events.length >= 200) return;
          g.events.add(NostrEvent.fromJson(m[2] as Json));
          _wait(g);
        case 'END':
          final g = l.gets[m[1]];
          g?.finish(m[2] == true ? g.events : null);
        case 'GOT':
          unawaited(_engine._gotDirectly(l.contact, m[1] as String));
      }
    } catch (_) {
      // Contacts are not trusted to make sense.
    }
  }

  Future<void> _serve(_Link l, int n, String msg, int part) async {
    var ok = false;
    try {
      await for (final batch in _engine._handOut(l.contact, msg, part)) {
        for (final e in batch) {
          if (l.gone) return;
          await _write(l, ['PIECE', n, e.toJson()]);
        }
      }
      ok = true;
    } catch (_) {
      // Locked, deleted, or not theirs to ask for.
    }
    if (!l.gone) await _write(l, ['END', n, ok]);
  }

  void _drop(_Link l, {bool failed = false, bool quiet = false}) {
    if (l.gone) return;
    l.gone = true;
    final wasOpen = l.open;
    l.open = false;
    if (_links[l.contact] == l) _links.remove(l.contact);
    for (final t in [l.hold, l.limit, l.idle]) {
      t?.cancel();
    }
    for (final c in l.oks.values.toList()) {
      c.complete(false);
    }
    l.oks.clear();
    for (final g in l.gets.values.toList()) {
      g.finish(null);
    }
    if (failed) {
      final count = (_pauses[l.contact]?.$2 ?? 0) + 1;
      final wait = Duration(minutes: min(30, 1 << min(count - 1, 5)));
      _pauses[l.contact] = (Engine._now + wait.inMilliseconds, count);
    }
    unawaited(l.wire?.close().catchError((Object _) {}));
    if (!quiet) _release(l);
    if (wasOpen) _engine._notify();
  }

  void forget(String contact) {
    final l = _links[contact];
    if (l != null) _drop(l);
  }

  /// Closes every connection. New ones are set up when needed.
  void closeAll() {
    for (final l in _links.values.toList()) {
      _drop(l);
    }
  }
}

/// Attachments that go straight to the recipient. The message leaves at once,
/// and the recipient fetches the pieces. What is still missing when the
/// connection ends goes to the relays as usual.
extension DirectMedia on Engine {
  /// Whether messages and files go straight to the other phone when possible.
  bool get sendsDirectly => db.get('direct') != '0';

  Future<void> setSendsDirectly(bool on) async {
    await _tx(() => db.put('direct', on ? '1' : '0'));
    if (!on) links.closeAll();
  }

  /// Lets go of messages whose attachment can be fetched from this phone.
  Future<void> _offerDirectly() async {
    for (final r in db.select(
      'SELECT o.msg, o.contact, x.chat FROM outbox o '
      'JOIN messages x ON x.id = o.msg JOIN media m ON m.msg = o.msg '
      'WHERE o.due = ?',
      [heldDue],
    )) {
      final msg = r['msg'] as String, c = r['contact'] as String;
      final owner = _ownerOf(c);
      if (r['chat'] == owner || owner == me) links.reach(c);
      // Part of it may already be on a relay. Then it goes on that way.
      if (!links.isOpen(c) ||
          db.select('SELECT 1 FROM uploads WHERE msg = ?', [msg]).isNotEmpty) {
        continue;
      }
      await _tx(() {
        db.execute('INSERT OR IGNORE INTO direct VALUES(?,?)', [msg, c]);
        db.execute(
          'UPDATE outbox SET due = 1 WHERE msg = ? AND contact = ? AND due = ?',
          [msg, c, heldDue],
        );
      });
      _pumpSoon();
    }
  }

  /// Messages with an attachment that somebody still has to get.
  List<String> _toUpload({required bool large}) => [
    for (final r in db.select(
      'SELECT m.msg FROM media m WHERE m.root IS ${large ? 'NOT ' : ''}NULL '
      'AND (EXISTS(SELECT 1 FROM outbox o WHERE o.msg = m.msg AND o.due = ?) '
      'OR EXISTS(SELECT 1 FROM direct d WHERE d.msg = m.msg)) ORDER BY m.rowid',
      [heldDue],
    ))
      if (_needRelays(r['msg'] as String).isNotEmpty) r['msg'] as String,
  ];

  /// Who needs [msg] to be on their relays, and which those are.
  Map<String, List<String>> _needRelays(String msg) => {
    for (final c in db.select(
      'SELECT c.id, c.relays FROM contacts c WHERE c.send_box IS NOT NULL AND ('
      'EXISTS(SELECT 1 FROM outbox o WHERE o.msg = ?1 AND o.contact = c.id AND o.due = ?2) '
      'OR EXISTS(SELECT 1 FROM direct d WHERE d.msg = ?1 AND d.contact = c.id))',
      [msg, heldDue],
    ))
      if (!links._holds(c['id'] as String) &&
          !(links.isOpen(c['id'] as String) &&
              db.select('SELECT 1 FROM direct WHERE msg = ? AND contact = ?', [
                msg,
                c['id'],
              ]).isNotEmpty))
        c['id'] as String: (jsonDecode(c['relays'] as String) as List)
            .cast<String>(),
  };

  /// Everything of [msg] is on a relay of [contact]. Part of a transaction.
  void _onRelay(String msg, String contact) {
    db.execute(
      'UPDATE outbox SET due = 1 WHERE msg = ? AND contact = ? AND due = ?',
      [msg, contact, heldDue],
    );
    db.execute('DELETE FROM direct WHERE msg = ? AND contact = ?', [
      msg,
      contact,
    ]);
  }

  Future<void> _gotDirectly(String contact, String msg) async {
    if (_closed) return;
    _handedOut.remove(msg);
    try {
      await _tx(
        () => db.execute('DELETE FROM direct WHERE msg = ? AND contact = ?', [
          msg,
          contact,
        ]),
      );
    } on StateError {
      // Closed just now.
    }
  }

  /// The pieces in one mailbox of an attachment. Throws unless this phone sent
  /// it to [contact] and can read it.
  Stream<List<NostrEvent>> _handOut(
    String contact,
    String msg,
    int part,
  ) async* {
    final media = _media(msg);
    final m = db.select(
      'SELECT m.box, m.sym, m.data, m.root FROM media m '
      'JOIN messages x ON x.id = m.msg JOIN receipts r ON r.msg = m.msg '
      'WHERE m.msg = ? AND x.sender = ? AND (r.contact = ? OR ? = x.sender) LIMIT 1',
      [msg, me, _ownerOf(contact), _ownerOf(contact)],
    ).single;
    if (media == null || part < 0) throw StateError('not here');
    final sym = safe.openBlob('sym $msg', m['sym'])!;
    if (m['root'] == null) {
      final data = safe.openBlob('data $msg', m['data'])!;
      for (var i = 0; i < pieceCount(data.length); i++) {
        yield [
          await Engine._sealAway(
            Uint8List.fromList(pieceOf(data, i)),
            m['box'] as String,
            sym,
          ),
        ];
      }
      return;
    }
    final count = largeCount(media.size), lists = listCount(media.size);
    final last = min(count, (part + 1) * piecesPerBox - 1);
    var n = part == 0 ? 1 - lists : part * piecesPerBox;
    while (n <= last) {
      final to = min(last, n + _batch - 1);
      final stored = _stored(msg, n, to)!;
      yield await LargeMedia._envelopesAway(msg, n, stored, sym, signed: false);
      n = to + 1;
      _handedOut[msg] = max(
        _handedOut[msg] ?? 0,
        (n - 1 + lists) / (count + lists),
      );
      _notify();
    }
  }
}
