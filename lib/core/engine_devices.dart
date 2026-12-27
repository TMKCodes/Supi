part of 'engine.dart';

/// The devices of an account, signed by its main device. That one started the
/// account, and its identity key is the account's.
///
/// Every other device has keys of its own and has signed that it belongs to the
/// account. So nobody can put somebody else's device on their list and have its
/// messages count as theirs.
class DeviceList {
  DeviceList._(this.account, this.rev, this.devices, this.text, this.sig);

  static const most = 3;

  final String account;
  final int rev;

  /// Each with the revision of the list that added it, the main one first.
  final Map<String, ({int since, String consent})> devices;

  final String text;
  final String sig;

  static final _id = RegExp(r'^05[0-9a-f]{64}$');

  factory DeviceList.sign(
    IdentityKeyPair account,
    int rev,
    Map<String, ({int since, String consent})> devices,
  ) {
    final id = SqlSignalStore.idOf(account.getPublicKey());
    final text = jsonEncode([
      id,
      rev,
      [
        for (final d in devices.entries)
          [d.key, d.value.since, d.value.consent],
      ],
    ]);
    return DeviceList._(id, rev, devices, text, _sign(account, _head + text));
  }

  static const _head = 'supi devices 1|';

  Json toJson() => {'l': text, 's': sig};

  /// Throws unless everything about it is right.
  factory DeviceList.fromJson(Json j) {
    final text = j['l'] as String, sig = j['s'] as String;
    if (text.length > 2000) throw const FormatException('bad list');
    final l = jsonDecode(text) as List;
    final account = l[0] as String, rev = l[1] as int;
    final devices = <String, ({int since, String consent})>{};
    for (final d in (l[2] as List).cast<List>()) {
      final id = d[0] as String;
      if (!_id.hasMatch(id) || devices.containsKey(id)) {
        throw const FormatException('bad device');
      }
      devices[id] = (since: d[1] as int, consent: d[2] as String);
    }
    if (!_id.hasMatch(account) ||
        rev < 1 ||
        devices.length > most ||
        devices.keys.firstOrNull != account ||
        !_verify(account, _head + text, sig)) {
      throw const FormatException('bad list');
    }
    for (final d in devices.entries.skip(1)) {
      if (!_verify(d.key, _consent(account, d.key), d.value.consent)) {
        throw const FormatException('a device that did not agree');
      }
    }
    return DeviceList._(account, rev, devices, text, sig);
  }

  static String _sign(IdentityKeyPair key, String text) => base64.encode(
    Curve.calculateSignature(
      key.getPrivateKey(),
      Uint8List.fromList(utf8.encode(text)),
    ),
  );

  static bool _verify(String id, String text, String sig) {
    // Verification changes the signature it is given. This one is a copy.
    final s = base64.decode(sig);
    return s.length == 64 &&
        Curve.verifySignature(
          IdentityKey.fromBytes(fromHex(id), 0).publicKey,
          Uint8List.fromList(utf8.encode(text)),
          s,
        );
  }

  static String _consent(String account, String device) =>
      'supi belongs 1|$account|$device';
}

/// A device that is about to join an account. It exists only in memory until the
/// account has arrived.
class Newcomer {
  Newcomer._(this._identity, this._registration, this._pre, this._signed);

  static Newcomer make() {
    final identity = generateIdentityKeyPair();
    int id() => Random.secure().nextInt(0xfffffe) + 1;
    return Newcomer._(
      identity,
      generateRegistrationId(false),
      PreKeyRecord(id(), Curve.generateKeyPair()),
      generateSignedPreKey(identity, id()),
    );
  }

  final IdentityKeyPair _identity;
  final int _registration;
  final PreKeyRecord _pre;
  final SignedPreKeyRecord _signed;
  final _box = NostrKey.generate();
  final _expires =
      DateTime.now().millisecondsSinceEpoch +
      const Duration(days: 30).inMilliseconds;

  String get id => SqlSignalStore.idOf(_identity.getPublicKey());

  /// What the main device needs, to put this one on the list of [account].
  Json application(String account, String name) => {
    'consent': DeviceList._sign(_identity, DeviceList._consent(account, id)),
    'name': name,
    'invite': Invite.create(
      identity: _identity,
      registration: _registration,
      preKey: _pre,
      signedPreKey: _signed,
      mailbox: _box.pub,
      expires: _expires,
      name: name,
      // The main device replaces them with its own, which come along.
      relays: publicRelays.take(1).toList(),
    ),
  };

  /// Makes the account in [db] use this device's own keys.
  void moveIn(Database db) {
    final account = db.get('account');
    if (account == null || db.get('identity') != null) {
      throw const FormatException('not for a new device');
    }
    db.execute('BEGIN');
    db.put('identity', base64.encode(_identity.serialize()));
    db.put('registration', '$_registration');
    db.execute('INSERT INTO prekeys VALUES(?,?)', [_pre.id, _pre.serialize()]);
    db.execute('INSERT INTO signed_prekeys VALUES(?,?)', [
      _signed.id,
      _signed.serialize(),
    ]);
    db.execute('INSERT INTO mailboxes VALUES(?,?,NULL,?,?,?,?)', [
      _box.pub,
      _box.priv,
      account,
      _pre.id,
      _signed.id,
      _expires,
    ]);
    db.execute('COMMIT');
  }
}

/// One of this user's own devices, for the settings.
typedef OwnDevice = ({String id, String name, bool isThis, bool isMain});

/// Several devices per account. Each is a peer of its own underneath, with its
/// own sessions and mailboxes, and a row in the table of contacts whose owner is
/// the account. Everything that people see goes by account.
extension Devices on Engine {
  bool get isMain => self == me;

  /// For a contact to be told apart from their devices.
  String _ownerOf(String device) =>
      db.select('SELECT owner FROM contacts WHERE id = ?', [
            device,
          ]).firstOrNull?['owner']
          as String? ??
      device;

  /// The devices of [account] that this one sends to. For this user's own
  /// account, the other ones.
  List<String> devicesOf(String account) => [
    for (final r in db.select(
      'SELECT id FROM contacts WHERE owner = ? ORDER BY rowid',
      [account],
    ))
      r['id'] as String,
  ];

  List<OwnDevice> get ownDevices {
    final ids = _listOf(me)?.devices.keys ?? [me];
    final names = jsonDecode(db.get('names') ?? '{}') as Map;
    return [
      for (final id in ids)
        (
          id: id,
          name: names[id] as String? ?? (id == me ? 'Main device' : 'Device'),
          isThis: id == self,
          isMain: id == me,
        ),
    ];
  }

  DeviceList? _listOf(String account) {
    final r = db.select('SELECT list FROM lists WHERE account = ?', [
      account,
    ]).firstOrNull;
    return r == null
        ? null
        : DeviceList.fromJson(jsonDecode(r['list'] as String) as Json);
  }

  int _revOf(String account) =>
      db.select('SELECT rev FROM lists WHERE account = ?', [
            account,
          ]).firstOrNull?['rev']
          as int? ??
      0;

  /// Queues [payload] for every device of [account]. It names the list it went
  /// by, so that newer devices get it from the older ones.
  void _send(
    String account,
    Json payload, {
    String? pid,
    String? msg,
    bool ack = true,
    bool first = false,
    bool held = false,
  }) {
    var to = devicesOf(account);
    if (to.isEmpty) {
      if (account == me) return;
      to = [account];
    }
    final rev = _revOf(account), id = pid ?? Engine._newId();
    for (final d in to) {
      _queue(
        d,
        {...payload, 'dv': rev},
        pid: id,
        msg: msg,
        ack: ack,
        first: first,
        held: held,
      );
    }
  }

  /// Tells this user's other devices what happened on this one, in [chat].
  void _mirror(
    String chat,
    Json payload, {
    String? pid,
    String? msg,
    bool ack = true,
    bool held = false,
  }) => _send(
    me,
    {...payload, if (payload['g'] == null) 'to': chat},
    pid: pid,
    msg: msg,
    ack: ack,
    held: held,
  );

  List<String> get _accounts => [
    for (final r in db.select(
      "SELECT DISTINCT owner FROM contacts WHERE owner != '-'",
    ))
      r['owner'] as String,
  ];

  /// What concerns the whole account and not one connection.
  static const _shared = {
    'msg', 'react', 'del', 'timer', 'read', 'group', 'leave', 'profile', //
    'picture', 'seen', 'state', 'contact', 'forget', 'verified', 'prefs',
  };

  /// The sender did not know all of this user's devices yet.
  Future<void> _passOn(String account, Json p) async {
    final mine = _listOf(me);
    if (mine == null || !_shared.contains(p['t'])) return;
    final knew = p['dv'] as int? ?? 0;
    for (final d in mine.devices.entries) {
      if (d.key == self || d.key == me || d.value.since <= knew) continue;
      if (p['d'] == d.key) continue;
      final id = Engine._newId();
      final payload = {'t': 'fwd', 'from': account, 'p': p};
      _queue(d.key, payload, pid: id);
      if (!safe.locked) continue;
      // It could not be opened again to be sent, so it is encrypted for its way
      // at once. Without keys for that yet, it stays open for these moments.
      final row =
          db.select('SELECT id FROM outbox WHERE contact = ? AND pid = ?', [
                d.key,
                id,
              ]).first['id']
              as int;
      final text = jsonEncode(payload);
      if (_epoch(d.key) != null) {
        await _sealRow(d.key, row, id, text);
      } else {
        db.execute('UPDATE outbox SET closed = 0, payload = ? WHERE id = ?', [
          text,
          row,
        ]);
      }
    }
  }

  // --- meeting -------------------------------------------------------------

  /// Two devices that never met need keys from each other. One of them makes an
  /// invite for the other, and devices that know both carry it. Returns whether
  /// there are new mailboxes.
  ///
  /// With [again], it makes another one for that device, which lost the first.
  Future<bool> _meet({String? again}) async {
    var changed = false;
    for (final r in db.select(
      "SELECT id, owner FROM contacts c WHERE send_box IS NULL AND owner != '-' "
      'AND id > ? AND (id = ? OR NOT EXISTS(SELECT 1 FROM mailboxes '
      'WHERE expected = c.id OR contact = c.id))',
      [self, again],
    )) {
      final to = r['id'] as String;
      final ways = db.select(
        'SELECT id FROM contacts WHERE send_box IS NOT NULL AND owner IN (?,?)',
        [r['owner'], me],
      );
      if (ways.isEmpty) continue;
      final code = await _createInvite(
        expected: to,
        life: const Duration(days: 30),
      );
      changed = true;
      for (final w in ways) {
        _queue(w['id'] as String, {
          't': 'carry',
          'to': to,
          'invite': code,
          'list': ?_listOf(me)?.toJson(),
          'n': 0,
        });
      }
    }
    return changed;
  }

  // Versions of Supi from before linked devices confirm the news about them and
  // throw it away. After an update, they have to hear it again.

  /// Once, after the update that brought linked devices: tells everybody that
  /// this version knows them, and which lists it has.
  void _sayHere() {
    if (db.get('here') != null) return;
    for (final r in db.select(
      "SELECT id, owner FROM contacts WHERE send_box IS NOT NULL AND owner != '-'",
    )) {
      _queue(r['id'] as String, {
        't': 'here',
        'dv': _revOf(r['owner'] as String),
      });
    }
    db.put('here', '1');
  }

  /// [knows] is the list of this account that [device] has. Older versions do
  /// not say.
  void _tellAgain(String device, String account, Object? knows) {
    if (knows is! int || account == me || account == '-') return;
    if (knows >= _revOf(me)) return;
    final waiting = db.select(
      "SELECT 1 FROM outbox WHERE contact = ? AND closed = 0 AND sends < 2 "
      "AND payload LIKE '{\"t\":\"devices\"%'",
      [device],
    );
    if (waiting.isNotEmpty) return;
    _queue(device, {
      't': 'devices',
      'list': _listOf(me)!.toJson(),
      'again': true,
    });
  }

  /// Asks those devices of [account] for an invite whose turn it is to make one.
  void _askToMeet(String account) {
    for (final r in db.select(
      'SELECT id FROM contacts WHERE owner = ? AND send_box IS NULL AND id < ?',
      [account, self],
    )) {
      for (final w in db.select(
        'SELECT id FROM contacts WHERE send_box IS NOT NULL AND owner = ?',
        [account],
      )) {
        _queue(w['id'] as String, {
          't': 'carry',
          'to': r['id'],
          'ask': self,
          'n': 0,
        });
      }
    }
  }

  Future<bool> _applyCarry(String from, Json p) async {
    final to = p['to'] as String;
    if (to != self) {
      final n = p['n'] as int, owner = _ownerOf(to);
      // Only on the way to or from this user's own devices.
      if (n > 2 || (from != me && owner != me)) return false;
      if (db.select('SELECT 1 FROM contacts WHERE id = ?', [to]).isEmpty) {
        return false;
      }
      final way = db.select(
        'SELECT id FROM contacts WHERE owner = ? AND send_box IS NOT NULL '
        'AND id != ? ORDER BY id != ? LIMIT 1',
        [owner, p['d'], to],
      ).firstOrNull;
      // Without a way yet, it waits for the introduction like anything else.
      _queue(way?['id'] as String? ?? to, {
        't': 'carry',
        'to': to,
        'invite': ?p['invite'],
        'ask': ?p['ask'],
        'list': ?p['list'],
        'n': n + 1,
      });
      return false;
    }
    if (p['ask'] case final String who) {
      if (from != me && _ownerOf(who) != from) return false;
      final made =
          db.select('SELECT count(*) n FROM mailboxes WHERE expected = ?', [
                who,
              ]).first['n']
              as int;
      return made < 5 && await _meet(again: who);
    }
    final invite = Invite.parse(p['invite'] as String);
    if (invite.isExpired || invite.id == self) return false;
    if (from != me &&
        from != invite.account &&
        contact(invite.account) == null) {
      return false;
    }
    if (p['list'] != null) {
      final list = DeviceList.fromJson(p['list'] as Json);
      if (list.account != invite.account) {
        throw const FormatException('wrong list');
      }
      _applyList(list);
    }
    if (!_isListed(invite.account, invite.id)) return false;
    await _acceptInvite(invite, hidden: true);
    return true;
  }

  bool _isListed(String account, String device) =>
      device == account ||
      (_listOf(account)?.devices.containsKey(device) ?? false);

  // --- lists ---------------------------------------------------------------

  /// Takes over a newer list. Devices that are no longer on it lose their keys
  /// and mailboxes here, so that they can neither read nor write any more.
  void _applyList(DeviceList l) {
    if (l.rev <= _revOf(l.account)) return;
    final known = devicesOf(l.account);
    final met = db.select(
      'SELECT 1 FROM contacts WHERE owner = ? AND send_box IS NOT NULL',
      [l.account],
    ).isNotEmpty;
    for (final d in l.devices.keys) {
      if (d == self && l.account != me || d == me && l.account != me) {
        throw const FormatException('not theirs');
      }
      final owner = db.select('SELECT owner FROM contacts WHERE id = ?', [
        d,
      ]).firstOrNull?['owner'];
      if (owner != null && owner != l.account) {
        throw const FormatException('not theirs');
      }
    }
    _keepList(l);
    if (!l.devices.containsKey(self) && l.account == me) {
      // Removed on the main device.
      db.put('unlinked', '1');
      return;
    }
    final name = l.account == me ? this.name : nameOf(l.account);
    for (final d in l.devices.keys) {
      if (d == self || known.contains(d)) continue;
      _addPeer(d, l.account, name);
    }
    for (final d in known) {
      if (!l.devices.containsKey(d)) _dropPeer(d);
    }
    if (l.account != me &&
        met &&
        chat(l.account) != null &&
        l.devices.keys.any((d) => !known.contains(d))) {
      _note(l.account, '$name now also uses Supi on another device');
    }
  }

  void _keepList(DeviceList l) => db.execute(
    'INSERT OR REPLACE INTO lists VALUES(?,?,?)',
    [l.account, l.rev, jsonEncode(l.toJson())],
  );

  void _addPeer(String id, String owner, String name) => db.execute(
    'INSERT OR IGNORE INTO contacts(id, name, relays, hidden, owner) '
    "VALUES(?,?,'[]',1,?)",
    [id, Engine.cleanName(name), owner],
  );

  void _dropPeer(String id) {
    links.forget(id);
    db.execute('DELETE FROM contacts WHERE id = ?', [id]);
    db.execute('DELETE FROM sessions WHERE addr = ?', [id]);
    db.execute('DELETE FROM mailboxes WHERE expected = ?', [id]);
  }

  /// Tells everybody about this account's devices.
  void _announceList() {
    final list = _listOf(me)!.toJson();
    for (final c in db.select('SELECT id FROM contacts')) {
      _queue(c['id'] as String, {'t': 'devices', 'list': list});
    }
  }

  /// Gives this user's other devices a new contact.
  void _shareContact(String account) {
    final c = contact(account)!;
    _send(me, {
      't': 'contact',
      'id': account,
      'name': c.name,
      'list': ?_listOf(account)?.toJson(),
    });
  }

  Future<bool> _applyContact(Json p) async {
    final id = p['id'] as String;
    if (!DeviceList._id.hasMatch(id) || id == me) {
      throw const FormatException('bad contact');
    }
    final isNew = chat(id) == null;
    _addPeer(id, id, p['name'] as String);
    db.execute('UPDATE contacts SET hidden = 0 WHERE id = ?', [id]);
    _ensureChat(id);
    if (isNew) _note(id, 'You added ${nameOf(id)}');
    if (p['list'] != null) {
      final l = DeviceList.fromJson(p['list'] as Json);
      if (l.account == id) _applyList(l);
    }
    return _meet();
  }

  /// What only another device of this user may say.
  Future<bool> _applyOwn(String type, Json p, List<Message> fresh) async {
    switch (type) {
      case 'fwd':
        final from = p['from'] as String;
        final inner = p['p'] as Json;
        if (!_shared.contains(inner['t'])) return false;
        final key = '$from:${inner['i']}';
        if (db.select('SELECT 1 FROM seen WHERE id = ?', [key]).isNotEmpty) {
          return false;
        }
        _markSeen(key);
        if (from != me) _addPeer(from, from, _groupName(from));
        return _apply(from, {...inner, 'd': from}, fresh);
      case 'contact':
        return _applyContact(p);
      case 'forget':
        _forgetContact(p['id'] as String);
        return true;
      case 'verified':
        db.execute('UPDATE contacts SET verified = ? WHERE id = ?', [
          p['v'] == true ? 1 : 0,
          p['id'],
        ]);
      case 'prefs':
        db.put('receipts', p['receipts'] == true ? '1' : '0');
      case 'names':
        db.put('names', jsonEncode((p['names'] as Map).cast<String, String>()));
      case 'seen':
        final now = Engine._now;
        for (final id in (p['ids'] as List).cast<String>()) {
          if (message(id) == null) _markSeen('seen:$id');
          _markOneRead(id, now);
        }
      case 'state':
        db.execute(
          'UPDATE messages SET status = max(status, ?) WHERE id = ? AND sender = ?',
          [Delivery.delivered.index, p['m'], me],
        );
      case 'bye':
        final d = p['d'] as String;
        if (isMain && d != me) await _unlist(d);
        return true;
    }
    return false;
  }

  void _markOneRead(String id, int now) => db.execute(
    'UPDATE messages SET unread = 0, '
    'expires = CASE WHEN timer > 0 THEN ? + timer * 1000 ELSE NULL END '
    'WHERE id = ? AND unread = 1',
    [now, id],
  );

  // --- linking and removing ------------------------------------------------

  bool get canLink => isMain && ownDevices.length < DeviceList.most;

  /// Puts a new device on the list, and writes a copy of the account for it to
  /// [copy], without any key of this device. Nobody else hears about it before
  /// [confirmDevice]. Returns its identity and the key of the copy.
  Future<(String, Uint8List)> admitDevice(
    Json application, {
    required String thisName,
    required File copy,
    required Uint8List databaseKey,
  }) async {
    final invite = Invite.parse(application['invite'] as String);
    final id = invite.id, consent = application['consent'] as String;
    final identity = await _signal.getIdentityKeyPair();
    await _tx(() async {
      if (!canLink) throw StateError('too many devices');
      if (invite.account != id ||
          id == self ||
          db.select('SELECT 1 FROM contacts WHERE id = ?', [id]).isNotEmpty) {
        throw const FormatException('not a new device');
      }
      final rev = _revOf(me) + 1;
      final list = DeviceList.sign(identity, rev, {
        ...?_listOf(me)?.devices,
        if (_listOf(me) == null) me: (since: 0, consent: ''),
        id: (since: rev, consent: consent),
      });
      // The same checks that everybody else makes.
      DeviceList.fromJson(list.toJson());
      _keepList(list);
      final names = {
        for (final d in ownDevices) d.id: d.name,
        me: thisName,
        id: Engine.cleanName(application['name'] as String),
      };
      db.put('names', jsonEncode(names));
      _addPeer(id, me, name);
      await _acceptInvite(invite, hidden: true, owner: me);
      db.execute('UPDATE contacts SET relays = ? WHERE id = ?', [
        jsonEncode(relays),
        id,
      ]);
    });
    _listen();
    _pumpSoon();
    final key = randomBytes(32);
    try {
      await _copyFor(id, copy, databaseKey, key, identity);
    } catch (_) {
      await removeDevice(id);
      rethrow;
    }
    return (id, key);
  }

  Future<void> _copyFor(
    String id,
    File copy,
    Uint8List databaseKey,
    Uint8List key,
    IdentityKeyPair identity,
  ) async {
    // While nothing else writes.
    final done = _lock.then((_) async {
      if (_closed) throw StateError('closed');
      final r = db.select('PRAGMA wal_checkpoint(TRUNCATE)').first;
      if (r.values.first != 0) throw StateError('still in use');
      final path = db.select('PRAGMA database_list').first['file'] as String;
      await File(path).copy(copy.path);
    });
    _lock = done.then((_) {}, onError: (_) {});
    await done;
    final c = openEncrypted(copy.path, databaseKey);
    try {
      c.execute('BEGIN');
      for (final t in [
        'sessions', 'prekeys', 'signed_prekeys', 'mailboxes', 'outbox', //
        'epochs', 'asks', 'direct', 'uploads',
      ]) {
        c.execute('DELETE FROM $t');
      }
      c.execute(
        "DELETE FROM kv WHERE k IN ('identity','registration','safe.key',"
        "'notify','lockAfter','secure') OR k LIKE 'sync:%'",
      );
      c.execute("DELETE FROM contacts WHERE id = ? OR owner = '-'", [id]);
      c.execute('UPDATE contacts SET send_box = NULL');
      c.execute(
        'INSERT INTO contacts(id, name, relays, hidden, owner) VALUES(?,?,?,1,?)',
        [me, name, jsonEncode(relays), me],
      );
      c.put('account', me);
      c.put('cert', DeviceList._sign(identity, Invite.certified(me, id)));
      // Without a passphrase, the safe has to open there too.
      if (!safe.hasPassphrase) {
        c.put('safe.key', base64.encode(safe.takeAlong()));
      }
      c.execute('COMMIT');
      // Rewrites the whole file, under a key of its own.
      c.execute('PRAGMA journal_mode = DELETE');
      c.execute('VACUUM');
      c.execute("PRAGMA rekey = \"raw:${toHex(key)}\"");
    } finally {
      c.close();
    }
  }

  /// The new device runs. Now everybody may know.
  Future<void> confirmDevice(String id) async {
    final changed = await _tx(() {
      _announceList();
      _send(me, {'t': 'names', 'names': jsonDecode(db.get('names')!)});
      return _meet();
    });
    if (changed) _listen();
    _pumpSoon();
  }

  /// Takes a device off the account. It erases itself when it hears of it, and
  /// nobody sends it anything any more.
  Future<void> removeDevice(String id) async {
    if (!isMain) throw StateError('only the main device can do this');
    await _tx(() => _unlist(id));
    _listen();
    _pumpSoon();
  }

  Future<void> _unlist(String id) async {
    final old = _listOf(me);
    if (old == null || id == me || !old.devices.containsKey(id)) return;
    _keepList(
      DeviceList.sign(
        await _signal.getIdentityKeyPair(),
        old.rev + 1,
        {...old.devices}..remove(id),
      ),
    );
    links.forget(id);
    // Kept only to be told.
    db.execute('DELETE FROM outbox WHERE contact = ?', [id]);
    db.execute("UPDATE contacts SET owner = '-' WHERE id = ?", [id]);
    final names = jsonDecode(db.get('names') ?? '{}') as Map..remove(id);
    db.put('names', jsonEncode(names));
    _announceList();
  }

  /// Before this device forgets the account: the main one takes it off the list.
  Future<void> sayGoodbye() async {
    if (isMain || _closed) return;
    final id = Engine._newId();
    await _tx(() => _queue(me, {'t': 'bye'}, pid: id));
    _pumpSoon();
    // Gone once a relay or the other device has it.
    for (var i = 0; i < 40 && !_closed; i++) {
      final r = db.select('SELECT sends FROM outbox WHERE pid = ?', [
        id,
      ]).firstOrNull;
      if (r == null || (r['sends'] as int) > 0) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }
}
