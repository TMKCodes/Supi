import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:sqlite3/sqlite3.dart';

import 'call_signal.dart';
import 'forwarder.dart';
import 'invite.dart';
import 'large.dart';
import 'media.dart';
import 'models.dart';
import 'nostr.dart';
import 'quantum.dart';
import 'relay_pool.dart';
import 'safe.dart';
import 'store.dart';

part 'engine_devices.dart';
part 'engine_large.dart';
part 'engine_links.dart';

typedef Json = Map<String, dynamic>;

/// Runs the messenger on this device: keys, sessions, delivery and storage.
///
/// Every state change happens inside a database transaction guarded by [_tx],
/// so a crash can never separate a ratchet step from the message it decrypted.
class Engine {
  Engine._(this.db) : _signal = SqlSignalStore(db), safe = Safe(db) {
    self = SqlSignalStore.idOf(_signal.identityPublic);
    me = db.get('account') ?? self;
    pool = RelayPool(
      onEvents: _onEvents,
      sinceFor: _since,
      onSynced: (relay, t) => db.put('sync:$relay', '$t'),
      onStatus: () {
        _notify();
        _pumpSoon();
        _uploadSoon();
        _collectSoon();
      },
    );
  }

  static const maxTextBytes = 12000;
  static const maxNameBytes = 60;
  static const maxGroup = 50;
  static const inviteLife = Duration(days: 7);

  /// How long a call rings. One that arrives later was missed.
  static const callLife = Duration(seconds: 60);

  /// Profile creation. No account, phone number or network access involved.
  static Engine create(Database db, String name, {List<String>? relays}) {
    final list = relays ?? (publicRelays.toList()..shuffle(Random.secure()));
    db.execute('BEGIN');
    db.put('identity', base64.encode(generateIdentityKeyPair().serialize()));
    db.put('registration', '${generateRegistrationId(false)}');
    db.put('name', cleanName(name));
    db.put('relays', jsonEncode(relays ?? list.take(3).toList()));
    db.execute('COMMIT');
    return Engine._(db);
  }

  /// Null when no profile exists yet.
  static Engine? load(Database db) =>
      db.get('identity') == null ? null : Engine._(db);

  final Database db;
  final SqlSignalStore _signal;

  /// Holds what people wrote. While it is locked, messages are still received
  /// and put away, but nothing can be read.
  final Safe safe;
  late final RelayPool pool;
  late final Links links = Links._(this);

  /// How much of a large attachment somebody has fetched from this phone.
  final _handedOut = <String, double>{};

  /// This user's identity key: the one of the account's main device.
  late final String me;

  /// The identity key of this device. The same as [me] on the main one.
  late final String self;

  /// Called when the main device has taken this one off the account.
  void Function()? onUnlinked;

  final _changes = StreamController<void>.broadcast();
  final _incoming = StreamController<Message>.broadcast();
  Stream<void> get changes => _changes.stream;
  Stream<Message> get incoming => _incoming.stream;

  final _calls = StreamController<CallSignal>.broadcast();
  final _heardCalls = <CallSignal>[];
  final _heardLinks = <(String, Json)>[];

  /// What other phones say about calls, once safely stored as received.
  Stream<CallSignal> get calls => _calls.stream;

  /// Reports internal failures during development and tests. Never message text.
  static void Function(Object error, StackTrace stack)? onError;

  Timer? _sweeper;
  Timer? _pumpTimer;
  bool _pumping = false;
  bool _pumpAgain = false;
  bool _closed = false;
  Future<void> _lock = Future.value();
  Future<void> _pumpWork = Future.value();

  // Attachments have queues of their own, so a slow one never holds up text.
  late final _uploads = _Worker(_uploadAll);
  late final _collects = _Worker(_collectAll);
  // Large ones take minutes, so they do not hold up small ones either.
  late final _largeUploads = _Worker(_uploadLarge);
  late final _largeCollects = _Worker(_collectLarge);
  void _uploadSoon() {
    if (_closed) return;
    _uploads.soon();
    _largeUploads.soon();
  }

  void _collectSoon() {
    if (_closed) return;
    _collects.soon();
    _largeCollects.soon();
  }

  // --- lifecycle -----------------------------------------------------------

  void start() {
    // Left behind when the app was closed while preparing one.
    db.execute('DELETE FROM pieces WHERE msg NOT IN (SELECT msg FROM media)');
    sweep();
    unawaited(
      _tx(() {
            _askWhereMissing();
            _sayHere();
            return _meet();
          })
          .then((changed) {
            if (changed) _listen();
            if (db.get('unlinked') != null) onUnlinked?.call();
            _pumpSoon();
          })
          .catchError((_) {}),
    );
    _sweeper = Timer.periodic(const Duration(seconds: 1), (_) => sweep());
    _listen();
    _pumpSoon();
    _uploadSoon();
    _collectSoon();
  }

  /// Called when mail starts to arrive, before it has been opened.
  void Function()? onMail;

  /// Does less often what only matters while somebody is looking.
  void setBackground(bool on) {
    if (_closed) return;
    pool.background = on;
    _sweeper?.cancel();
    _sweeper = Timer.periodic(Duration(seconds: on ? 60 : 1), (_) => sweep());
  }

  /// Reconnect right away, for example when the app returns to the screen.
  void wake() {
    sweep();
    pool.wake();
    _pumpSoon();
    _uploadSoon();
    _collectSoon();
  }

  Future<void> close() async {
    _closed = true;
    _sweeper?.cancel();
    _pumpTimer?.cancel();
    _uploads.stop();
    _collects.stop();
    _largeUploads.stop();
    _largeCollects.stop();
    links.closeAll();
    await pool.close();
    await _pumpWork;
    await _uploads.work;
    await _collects.work;
    await _largeUploads.work;
    await _largeCollects.work;
    await _lock;
    await _changes.close();
    await _incoming.close();
    await _calls.close();
    safe.dropPen();
    db.close();
  }

  void _notify() {
    if (!_closed) _changes.add(null);
  }

  // --- locking -------------------------------------------------------------

  /// Forgets the key to everything people wrote. Receiving goes on.
  void lock() {
    safe.lock();
    _notify();
  }

  /// False if the passphrase is wrong.
  Future<bool> unlock(String passphrase) async {
    if (!await safe.unlock(passphrase)) return false;
    final fresh = <Message>[];
    if (await _tx(() => _replayHeld(fresh))) _listen();
    fresh.forEach(_incoming.add);
    _pumpSoon();
    _uploadSoon();
    _collectSoon();
    return true;
  }

  /// Null removes the passphrase. Only possible while unlocked.
  Future<void> setPassphrase(String? passphrase) =>
      safe.setPassphrase(passphrase, _tx);

  Future<T> _tx<T>(FutureOr<T> Function() body) {
    final result = _lock.then((_) async {
      if (_closed) throw StateError('closed');
      db.execute('BEGIN IMMEDIATE');
      try {
        final r = await body();
        db.execute('COMMIT');
        return r;
      } catch (_) {
        // SQLite has already done so by itself if the phone's storage is full.
        if (!db.autocommit) db.execute('ROLLBACK');
        _pictures.clear();
        safe.dropPen();
        rethrow;
      }
    });
    _lock = result.then((_) {}, onError: (_) {});
    return result.whenComplete(_notify);
  }

  static int get _now => DateTime.now().millisecondsSinceEpoch;
  static String _newId() => toHex(randomBytes(16));

  // --- profile and settings ------------------------------------------------

  String get name => db.get('name')!;
  List<String> get relays =>
      (jsonDecode(db.get('relays')!) as List).cast<String>();
  bool get sendsReadReceipts => db.get('receipts') != '0';

  Future<void> setReadReceipts(bool on) async {
    await _tx(() {
      db.put('receipts', on ? '1' : '0');
      _send(me, {'t': 'prefs', 'receipts': on});
    });
    _pumpSoon();
  }

  Future<void> setName(String name) => _tx(() {
    db.put('name', cleanName(name));
    for (final a in _accounts) {
      _send(a, {'t': 'profile', 'name': this.name});
    }
  });

  // The same bytes object is returned until the picture changes, so that the
  // interface does not decode it again and again.
  final _pictures = <String, Uint8List?>{};

  /// The profile picture of a contact or of this user, if there is one.
  Uint8List? picture(String id) => _pictures.putIfAbsent(
    id,
    () =>
        db.select('SELECT data FROM pictures WHERE id = ?', [
              id,
            ]).firstOrNull?['data']
            as Uint8List?,
  );

  /// Null removes the picture. It has to be a small square JPEG.
  Future<void> setPicture(Uint8List? jpg) async {
    if (jpg != null && !isPicture(jpg)) throw ArgumentError('bad picture');
    await _tx(() {
      final before = db.select('SELECT version FROM pictures WHERE id = ?', [
        me,
      ]).firstOrNull?['version'];
      _storePicture(me, jpg, max(_now, (before as int? ?? 0) + 1));
      final p = _myPicture!;
      for (final a in _accounts) {
        _send(a, p);
      }
    });
    _pumpSoon();
  }

  void _storePicture(String id, Uint8List? jpg, int version) {
    db.execute('INSERT OR REPLACE INTO pictures VALUES(?,?,?)', [
      id,
      jpg,
      version,
    ]);
    _pictures.remove(id);
  }

  void _sendPicture(String device) {
    if (_myPicture case final p?) _queue(device, p);
  }

  Json? get _myPicture {
    final r = db.select('SELECT * FROM pictures WHERE id = ?', [
      me,
    ]).firstOrNull;
    if (r == null) return null;
    final data = r['data'] as Uint8List?;
    return {
      't': 'picture',
      'v': r['version'],
      if (data != null) 'jpg': base64.encode(data),
    };
  }

  /// Changes where contacts deliver to. Old relays stay in use for a while so
  /// that nothing already on its way is lost.
  Future<void> setRelays(List<String> urls) async {
    final clean = urls.map(normalizeRelay).nonNulls.toSet().toList();
    if (clean.isEmpty || clean.length > Invite.maxRelays) {
      throw ArgumentError('choose 1 to ${Invite.maxRelays} relays');
    }
    await _tx(() {
      for (final old in relays) {
        if (!clean.contains(old)) {
          db.put('old:$old', '${_now + relayRetention.inMilliseconds}');
        }
      }
      db.put('relays', jsonEncode(clean));
      for (final c in db.select('SELECT id FROM contacts')) {
        _queue(c['id'] as String, {'t': 'relays', 'relays': clean});
      }
    });
    _listen();
  }

  static String cleanName(String s) {
    // Strip control and text direction characters used to fake names.
    var out = s
        .replaceAll(
          RegExp(
            '[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u2069\ufeff]',
          ),
          ' ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    while (utf8.encode(out).length > maxNameBytes) {
      out = String.fromCharCodes(out.runes.take(out.runes.length - 1));
    }
    return out.isEmpty ? 'Unnamed' : out;
  }

  // --- reading -------------------------------------------------------------

  Contact? contact(String id) {
    final r = db.select('SELECT * FROM contacts WHERE id = ?', [
      id,
    ]).firstOrNull;
    return r == null ? null : _contact(r);
  }

  Contact _contact(Row r) => Contact(
    r['id'] as String,
    r['name'] as String,
    verified: r['verified'] == 1,
  );

  /// People added directly. Group members who are not contacts are left out.
  List<Contact> get contacts => [
    for (final r in db.select(
      'SELECT * FROM contacts WHERE hidden = 0 ORDER BY name COLLATE NOCASE',
    ))
      _contact(r),
  ];

  Group? group(String id) {
    final r = db.select('SELECT * FROM groups WHERE id = ?', [id]).firstOrNull;
    if (r == null) return null;
    return Group(
      id: id,
      name: r['name'] as String,
      admin: r['admin'] as String,
      rev: r['rev'] as int,
      members: (jsonDecode(r['members'] as String) as Map).cast(),
      active: r['active'] == 1,
    );
  }

  String nameOf(String id, {Group? inGroup}) => id == me
      ? 'You'
      : contact(id)?.name ?? inGroup?.members[id] ?? 'Former member';

  Chat? chat(String id) {
    final r = db.select('SELECT * FROM chats WHERE id = ?', [id]).firstOrNull;
    if (r == null) return null;
    final g = group(id);
    final c = g == null ? contact(id) : null;
    final last = db.select(
      'SELECT * FROM messages WHERE chat = ? ORDER BY at DESC, rowid DESC LIMIT 1',
      [id],
    ).firstOrNull;
    return Chat(
      id: id,
      title: g?.name ?? c?.name ?? 'Unknown',
      timer: r['timer'] as int,
      unread:
          db.select(
                'SELECT count(*) n FROM messages WHERE chat = ? AND unread = 1',
                [id],
              ).first['n']
              as int,
      last: last == null ? null : _message(last, const {}),
      contact: c,
      group: g,
    );
  }

  List<Chat> get chats {
    final rows = db.select(
      '''
      SELECT id FROM chats ORDER BY
        coalesce((SELECT max(at) FROM messages WHERE chat = chats.id), created) DESC''',
    );
    return [for (final r in rows) chat(r['id'] as String)!];
  }

  /// Newest first.
  List<Message> messages(String chat, {int limit = 100}) {
    final reactions = <String, Map<String, String>>{};
    for (final r in db.select(
      'SELECT r.* FROM reactions r JOIN messages m ON m.id = r.msg WHERE m.chat = ?',
      [chat],
    )) {
      (reactions[r['msg'] as String] ??= {})[r['sender'] as String] =
          _text('emoji ${r['msg']} ${r['sender']}', r['emoji']) ?? '';
    }
    return [
      for (final r in db.select(
        'SELECT * FROM messages WHERE chat = ? ORDER BY at DESC, rowid DESC LIMIT ?',
        [chat, limit],
      ))
        _message(r, reactions[r['id']] ?? const {}),
    ];
  }

  Message? message(String id) {
    final r = db.select('SELECT * FROM messages WHERE id = ?', [
      id,
    ]).firstOrNull;
    return r == null ? null : _message(r, const {});
  }

  Message _message(Row r, Map<String, String> reactions) {
    final media = r['kind'] == 'media' ? _media(r['id'] as String) : null;
    // Its description was damaged or changed.
    final broken = r['kind'] == 'media' && media == null && !safe.locked;
    return Message(
      id: r['id'] as String,
      chat: r['chat'] as String,
      sender: r['sender'] as String,
      kind: broken ? 'text' : r['kind'] as String,
      body: broken ? _damaged : _body(r),
      at: DateTime.fromMillisecondsSinceEpoch(r['at'] as int),
      status: Delivery.values[r['status'] as int],
      replyTo: r['reply_to'] as String?,
      expires: r['expires'] == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(r['expires'] as int),
      reactions: reactions,
      media: media,
    );
  }

  static const _damaged = 'This message was damaged or changed on this phone.';

  String _body(Row r) =>
      _text('body ${r['id']}', r['body'], damaged: _damaged) ?? '';

  /// Like the safe, but calm about what somebody tampered with.
  String? _text(String what, Object? sealed, {String? damaged}) {
    try {
      return safe.openText(what, sealed);
    } on FormatException {
      return damaged;
    }
  }

  /// Null if there is none, or while locked.
  Media? _media(String msg) {
    final r = db.select('SELECT info, state FROM media WHERE msg = ?', [
      msg,
    ]).firstOrNull;
    final info = r == null ? null : _text('info $msg', r['info']);
    return info == null
        ? null
        : Media.fromJson(
            jsonDecode(info) as Json,
            state: MediaState.values[r!['state'] as int],
          );
  }

  /// The attachment itself, or null while it has not been collected.
  Uint8List? mediaBytes(String msg) {
    try {
      return safe.openBlob(
        'data $msg',
        db.select('SELECT data FROM media WHERE msg = ?', [
          msg,
        ]).firstOrNull?['data'],
      );
    } on FormatException {
      return null;
    }
  }

  String draft(String chat) =>
      _text(
        'draft $chat',
        db.select('SELECT draft FROM chats WHERE id = ?', [
          chat,
        ]).firstOrNull?['draft'],
      ) ??
      '';

  Future<void> setDraft(String chat, String text) => _tx(
    () => db.execute('UPDATE chats SET draft = ? WHERE id = ?', [
      text.isEmpty ? '' : safe.sealText('draft $chat', text),
      chat,
    ]),
  );

  // --- contacts ------------------------------------------------------------

  /// Makes a one-time invite with a mailbox of its own.
  Future<String> createInvite() async {
    final code = await _tx(() => _createInvite());
    _listen();
    return code;
  }

  Future<String> _createInvite({
    String? expected,
    Duration life = inviteLife,
  }) async {
    final box = NostrKey.generate();
    final expires = _now + life.inMilliseconds;
    int freshId(String table) {
      while (true) {
        final id = Random.secure().nextInt(0xfffffe) + 1;
        if (db.select('SELECT 1 FROM $table WHERE id = ?', [id]).isEmpty) {
          return id;
        }
      }
    }

    final pre = PreKeyRecord(freshId('prekeys'), Curve.generateKeyPair());
    final identity = await _signal.getIdentityKeyPair();
    final signed = generateSignedPreKey(identity, freshId('signed_prekeys'));
    await _signal.storePreKey(pre.id, pre);
    await _signal.storeSignedPreKey(signed.id, signed);
    db.execute('INSERT INTO mailboxes VALUES(?,?,NULL,?,?,?,?)', [
      box.pub,
      box.priv,
      expected,
      pre.id,
      signed.id,
      expires,
    ]);
    return Invite.create(
      identity: identity,
      registration: await _signal.getLocalRegistrationId(),
      preKey: pre,
      signedPreKey: signed,
      mailbox: box.pub,
      expires: expires,
      name: name,
      relays: relays,
      linked: isMain ? null : (account: me, cert: db.get('cert')!),
    );
  }

  /// Returns the chat with the inviter.
  Future<String> acceptInvite(Invite invite) async {
    if (invite.account == me) throw const FormatException('own invite');
    if (invite.isExpired) throw const FormatException('expired');
    await _tx(() => _acceptInvite(invite, hidden: false));
    _listen();
    _pumpSoon();
    return invite.account;
  }

  /// Connects to the one device that made [invite], and unless [hidden] shows
  /// its account as a contact.
  ///
  /// A device that is just being linked cannot say yet whose it is, so [owner]
  /// does.
  Future<void> _acceptInvite(
    Invite invite, {
    required bool hidden,
    String? owner,
  }) async {
    final account = owner ?? invite.account;
    if (_revOf(account) > 0 && !_isListed(account, invite.id)) {
      throw const FormatException('no longer a device of theirs');
    }
    final known = db.select(
      'SELECT send_box, owner FROM contacts WHERE id = ?',
      [invite.id],
    ).firstOrNull;
    if (known != null && known['owner'] != account) {
      throw const FormatException('belongs to somebody else');
    }
    final before = contact(account);
    if (account != me) _addPeer(account, account, invite.name);
    if (known != null && known['send_box'] != null) {
      if (!hidden && _unhide(account)) _shareContact(account);
      // Scanning again repairs a contact whose copy of this chat was deleted.
      if (hidden) return;
    }
    await SessionBuilder.fromSignalStore(
      _signal,
      SqlSignalStore.address(invite.id),
    ).processPreKeyBundle(invite.bundle);
    db.execute(
      '''INSERT INTO contacts(id, name, send_box, relays, hidden, owner) VALUES(?,?,?,?,1,?)
         ON CONFLICT(id) DO UPDATE SET send_box = excluded.send_box, relays = excluded.relays''',
      [
        invite.id,
        cleanName(invite.name),
        invite.mailbox,
        jsonEncode(invite.relays),
        account,
      ],
    );
    final box = NostrKey.generate();
    db.execute('INSERT INTO mailboxes(pub, priv, contact) VALUES(?,?,?)', [
      box.pub,
      box.priv,
      invite.id,
    ]);
    // The other phone may have lost its keys, so start this layer over too.
    db.execute('DELETE FROM epochs WHERE contact = ?', [invite.id]);
    db.execute('DELETE FROM asks WHERE contact = ?', [invite.id]);
    _queue(invite.id, {
      't': 'hello',
      'name': name,
      'box': box.pub,
      'relays': relays,
      'list': ?_listOf(me)?.toJson(),
      ..._newAsk(invite.id),
    }, first: true);
    _sendPicture(invite.id);
    if (!hidden) {
      final isNew = _unhide(account);
      if (before == null) {
        _note(account, 'You added ${cleanName(invite.name)}');
      }
      if (isNew) _shareContact(account);
    }
  }

  /// Puts [account] into the contacts and chats. Whether it was not there yet.
  bool _unhide(String account) {
    final isNew = db.select(
      'SELECT 1 FROM contacts c JOIN chats ON chats.id = c.id '
      'WHERE c.id = ? AND c.hidden = 0',
      [account],
    ).isEmpty;
    db.execute('UPDATE contacts SET hidden = 0 WHERE id = ?', [account]);
    _ensureChat(account);
    return isNew;
  }

  void _ensureChat(String id) => db.execute(
    'INSERT OR IGNORE INTO chats(id, created) VALUES(?,?)',
    [id, _now],
  );

  Future<void> setVerified(String id, bool verified) async {
    await _tx(() {
      db.execute('UPDATE contacts SET verified = ? WHERE id = ?', [
        verified ? 1 : 0,
        id,
      ]);
      _send(me, {'t': 'verified', 'id': id, 'v': verified});
    });
    _pumpSoon();
  }

  /// Sixty digits that match on both phones only when nobody is in between.
  Future<String> safetyNumber(String contact) => _safetyNumber(me, contact);

  static Future<String> _safetyNumber(String mine, String theirs) =>
      Isolate.run(() {
        final a = fromHex(mine), b = fromHex(theirs);
        return NumericFingerprintGenerator(5200)
            .createFor(
              1,
              a,
              IdentityKey.fromBytes(a, 0),
              b,
              IdentityKey.fromBytes(b, 0),
            )
            .displayableFingerprint
            .getDisplayText();
      });

  /// Deletes the chat, the keys and the mailbox. The other person has no way
  /// to reach this user afterwards.
  Future<void> removeContact(String id) async {
    await _tx(() {
      _forgetContact(id);
      _send(me, {'t': 'forget', 'id': id});
    });
    _listen();
    _pumpSoon();
  }

  void _forgetContact(String id) {
    if (id == me) return;
    db.execute('DELETE FROM chats WHERE id = ?', [id]);
    for (final d in {id, ...devicesOf(id)}) {
      _dropPeer(d);
    }
    db.execute('DELETE FROM lists WHERE account = ?', [id]);
    db.execute('DELETE FROM pictures WHERE id = ?', [id]);
    _pictures.remove(id);
    db.execute('DELETE FROM held WHERE contact = ?', [id]);
  }

  // --- groups --------------------------------------------------------------

  Future<String> createGroup(String name, List<String> contactIds) async {
    if (contactIds.isEmpty || contactIds.length >= maxGroup) {
      throw ArgumentError('groups have 2 to $maxGroup people');
    }
    final id = _newId();
    await _tx(() {
      db.execute('INSERT INTO groups VALUES(?,?,?,1,?,1)', [
        id,
        cleanName(name),
        me,
        jsonEncode({
          me: this.name,
          for (final c in contactIds) c: contact(c)!.name,
        }),
      ]);
      _ensureChat(id);
      _note(id, 'You created this group');
      _announce(group(id)!, contactIds);
    });
    _pumpSoon();
    return id;
  }

  Future<void> updateGroup(
    String id, {
    String? name,
    List<String> add = const [],
    List<String> remove = const [],
  }) async {
    final g = group(id)!;
    if (g.admin != me) throw StateError('only the admin can change a group');
    final members = {...g.members}
      ..addAll({for (final c in add) c: contact(c)!.name})
      ..removeWhere((k, _) => k != me && remove.contains(k));
    if (members.length > maxGroup) throw ArgumentError('group is full');
    await _tx(() {
      db.execute(
        'UPDATE groups SET name = ?, members = ?, rev = rev + 1 WHERE id = ?',
        [cleanName(name ?? g.name), jsonEncode(members), id],
      );
      _noteGroupChange(g, group(id)!);
      _announce(group(id)!, {...g.members.keys, ...members.keys});
    });
    _pumpSoon();
  }

  void _announce(Group g, Iterable<String> to) {
    for (final m in {...to, me}) {
      _send(m, {
        't': 'group',
        'g': g.id,
        'rev': g.rev,
        'name': g.name,
        // Someone who was removed only learns that they are out.
        'members': g.members.containsKey(m) ? g.members : <String, String>{},
        'timer': db.select('SELECT timer FROM chats WHERE id = ?', [
          g.id,
        ]).first['timer'],
      });
    }
  }

  Future<void> leaveGroup(String id) async {
    await _tx(() {
      final g = group(id)!;
      if (g.active) {
        for (final m in g.members.keys) {
          if (m != me) _send(m, {'t': 'leave', 'g': id});
        }
      }
      _mirror(id, {'t': 'leave', 'g': id});
      db.execute('UPDATE groups SET active = 0 WHERE id = ?', [id]);
      db.execute('DELETE FROM chats WHERE id = ?', [id]);
    });
    _pumpSoon();
  }

  // --- sending -------------------------------------------------------------

  List<String> _recipients(String chat) {
    final g = group(chat);
    if (g == null) return [chat];
    if (!g.active) throw StateError('no longer in this group');
    return [
      for (final m in g.members.keys)
        if (m != me) m,
    ];
  }

  Future<String> sendText(String chat, String text, {String? replyTo}) async {
    final body = text.trim();
    if (body.isEmpty || utf8.encode(body).length > maxTextBytes) {
      throw ArgumentError('message is empty or too long');
    }
    final id = _newId();
    await _tx(() => _addOutgoing(id, chat, 'text', body, replyTo));
    _pumpSoon();
    return id;
  }

  /// Sends a photo, voice message or file with an optional caption. The bytes
  /// are sent as they are, so remove hidden details such as location first.
  Future<String> sendMedia(
    String chat,
    Media media,
    Uint8List data, {
    String caption = '',
    String? replyTo,
  }) async {
    final body = caption.trim();
    if (utf8.encode(body).length > maxTextBytes) {
      throw ArgumentError('caption is too long');
    }
    if (data.length != media.size || media.isLarge) {
      throw ArgumentError('wrong size');
    }
    // The same checks the recipient makes.
    Media.fromJson(media.toJson());
    if (!_looksRight(media, data)) throw ArgumentError('not a usable photo');
    final hashes = await _hashAway(data);
    final box = NostrKey.generate();
    final sym = randomBytes(32);
    final id = _newId();
    await _tx(() {
      _addOutgoing(id, chat, 'media', body, replyTo, {
        ...media.toJson(),
        'key': box.priv,
        'sym': base64.encode(sym),
        'sha': base64.encode(hashes),
      });
      db.execute(
        'INSERT INTO media(msg, info, hashes, box, sym, data, state) VALUES(?,?,?,?,?,?,?)',
        [
          id,
          safe.sealText('info $id', jsonEncode(media.toJson())),
          hashes,
          box.pub,
          safe.seal('sym $id', sym),
          safe.seal('data $id', data),
          MediaState.ready.index,
        ],
      );
    });
    _uploadSoon();
    return id;
  }

  static Future<Uint8List> _hashAway(Uint8List data) =>
      Isolate.run(() => hashPieces(data));

  static bool _looksRight(Media media, Uint8List data) =>
      media.kind != MediaKind.photo ||
      jpegSize(data) == (media.width, media.height);

  void _addOutgoing(
    String id,
    String chat,
    String kind,
    String body,
    String? replyTo, [
    Json? media,
  ]) {
    final timer = this.chat(chat)!.timer;
    final at = _now;
    final isGroup = group(chat) != null;
    db.execute(
      'INSERT INTO messages(id, chat, sender, kind, body, reply_to, at, timer, expires) '
      'VALUES(?,?,?,?,?,?,?,?,?)',
      [
        id,
        chat,
        me,
        kind,
        safe.sealText('body $id', body),
        replyTo,
        at,
        timer,
        timer > 0 ? at + timer * 1000 : null,
      ],
    );
    if (kind == 'text') {
      db.execute("UPDATE chats SET draft = '' WHERE id = ?", [chat]);
    }
    final payload = {
      't': 'msg',
      if (isGroup) 'g': chat,
      'body': body,
      're': ?replyTo,
      'at': at,
      if (timer > 0) 'timer': timer,
      'media': ?media,
    };
    for (final c in _recipients(chat)) {
      db.execute('INSERT INTO receipts VALUES(?,?,0)', [id, c]);
      _send(c, payload, pid: id, msg: id, held: media != null);
    }
    _mirror(chat, payload, pid: id, msg: id, held: media != null);
  }

  /// Pass null to take a reaction back.
  Future<void> react(String messageId, String? emoji) async {
    await _tx(() {
      final m = message(messageId);
      if (m == null || !m.isLive) return;
      _setReaction(messageId, me, emoji);
      final p = {
        't': 'react',
        if (group(m.chat) != null) 'g': m.chat,
        'm': messageId,
        'e': ?emoji,
      };
      for (final c in _recipients(m.chat)) {
        _send(c, p);
      }
      _mirror(m.chat, p);
    });
    _pumpSoon();
  }

  void _setReaction(String msg, String sender, String? emoji) {
    db.execute('DELETE FROM reactions WHERE msg = ? AND sender = ?', [
      msg,
      sender,
    ]);
    if (emoji != null) {
      db.execute('INSERT INTO reactions VALUES(?,?,?)', [
        msg,
        sender,
        safe.sealText('emoji $msg $sender', emoji),
      ]);
    }
  }

  Future<void> deleteForEveryone(String messageId) async {
    await _tx(() {
      final m = message(messageId);
      if (m == null || m.sender != me || !m.isLive) return;
      _markDeleted(messageId);
      final p = {
        't': 'del',
        if (group(m.chat) != null) 'g': m.chat,
        'm': messageId,
      };
      for (final c in _recipients(m.chat)) {
        _send(c, p);
      }
      _mirror(m.chat, p);
    });
    _pumpSoon();
  }

  void _markDeleted(String id) {
    db.execute(
      "UPDATE messages SET kind = 'deleted', body = '', unread = 0 WHERE id = ?",
      [id],
    );
    db.execute('DELETE FROM media WHERE msg = ?', [id]);
    db.execute('DELETE FROM reactions WHERE msg = ?', [id]);
    db.execute('DELETE FROM outbox WHERE msg = ?', [id]);
  }

  Future<void> deleteHere(String messageId) => _tx(() {
    db.execute('DELETE FROM messages WHERE id = ?', [messageId]);
  });

  Future<void> setTimer(String chat, int seconds) async {
    await _tx(() {
      final g = group(chat);
      if (g != null && g.admin != me) {
        throw StateError('only the admin can change this');
      }
      _applyTimer(chat, seconds, me);
      final p = {'t': 'timer', if (g != null) 'g': chat, 's': seconds};
      for (final c in _recipients(chat)) {
        _send(c, p);
      }
      _mirror(chat, p);
    });
    _pumpSoon();
  }

  void _applyTimer(String chat, int seconds, String who) {
    db.execute('UPDATE chats SET timer = ? WHERE id = ?', [seconds, chat]);
    final by = who == me ? 'You' : nameOf(who);
    _note(
      chat,
      seconds == 0
          ? '$by turned off disappearing messages'
          : '$by set messages to disappear after ${describeTimer(seconds)}',
    );
  }

  static String describeTimer(int s) => switch (s) {
    0 => 'Off',
    < 60 => '$s seconds',
    60 => '1 minute',
    < 3600 => '${s ~/ 60} minutes',
    3600 => '1 hour',
    < 86400 => '${s ~/ 3600} hours',
    86400 => '1 day',
    < 604800 => '${s ~/ 86400} days',
    604800 => '1 week',
    _ => '${s ~/ 604800} weeks',
  };

  Future<void> markRead(String chat) async {
    if (db.select(
      'SELECT 1 FROM messages WHERE chat = ? AND unread = 1 LIMIT 1',
      [chat],
    ).isEmpty) {
      return;
    }
    await _tx(() {
      final now = _now;
      final bySender = <String, List<String>>{};
      for (final r in db.select(
        'SELECT id, sender FROM messages WHERE chat = ? AND unread = 1',
        [chat],
      )) {
        (bySender[r['sender'] as String] ??= []).add(r['id'] as String);
      }
      // The disappearing timer starts once the message has been seen.
      db.execute(
        'UPDATE messages SET unread = 0, '
        'expires = CASE WHEN timer > 0 THEN ? + timer * 1000 ELSE NULL END '
        'WHERE chat = ? AND unread = 1',
        [now, chat],
      );
      for (final e in bySender.entries) {
        for (var i = 0; i < e.value.length; i += 200) {
          final ids = e.value.sublist(i, min(i + 200, e.value.length));
          _send(me, {'t': 'seen', 'ids': ids});
          if (sendsReadReceipts) {
            _send(e.key, {'t': 'read', 'ids': ids}, ack: false);
          }
        }
      }
    });
    _pumpSoon();
  }

  /// Removes everything whose time is up.
  void sweep() {
    final now = _now;
    final due = db.select('SELECT 1 FROM messages WHERE expires <= ? LIMIT 1', [
      now,
    ]).isNotEmpty;
    final last = int.parse(db.get('swept') ?? '0');
    if (!due && now - last < 3600000) return;
    unawaited(
      _tx<bool>(() {
            db.execute(
              'DELETE FROM outbox WHERE msg IN (SELECT id FROM messages WHERE expires <= ?)',
              [now],
            );
            db.execute('DELETE FROM messages WHERE expires <= ?', [now]);
            if (now - last < 3600000) return false;
            db.put('swept', '$now');
            for (final r in db.select(
              'SELECT * FROM mailboxes WHERE contact IS NULL AND expires <= ?',
              [now],
            )) {
              _burnPreKeys(r);
            }
            db.execute(
              'DELETE FROM mailboxes WHERE contact IS NULL AND expires <= ?',
              [now],
            );
            _retireEpochs(now);
            final cutoff = now - const Duration(days: 30).inMilliseconds;
            db.execute('DELETE FROM seen WHERE at < ?', [cutoff]);
            db.execute('DELETE FROM held WHERE at < ?', [cutoff]);
            db.execute('DELETE FROM outbox WHERE created < ?', [cutoff]);
            db.execute(
              "DELETE FROM kv WHERE k LIKE 'old:%' AND CAST(v AS INTEGER) < ?",
              [now],
            );
            db.execute(
              "DELETE FROM contacts WHERE owner = '-' "
              'AND id NOT IN (SELECT contact FROM outbox)',
            );
            return _meet();
          })
          .then((changed) {
            if (changed) _listen();
          })
          .catchError((_) {}),
    );
  }

  void _burnPreKeys(Row box) {
    db.execute('DELETE FROM prekeys WHERE id = ?', [box['prekey']]);
    db.execute('DELETE FROM signed_prekeys WHERE id = ?', [
      box['signed_prekey'],
    ]);
  }

  /// Sends something about a call. It is only worth anything now, so it goes
  /// ahead of messages, and what the same call still had waiting is dropped.
  Future<void> sendCall(CallSignal s) async {
    await _tx(() {
      final to = s.device == null ? devicesOf(s.contact) : [s.device!];
      if (s.step == CallStep.end) {
        for (final d in to) {
          db.execute(
            'DELETE FROM outbox WHERE contact = ? AND sealed IS NULL '
            "AND CASE WHEN closed = 1 THEN 0 ELSE json_extract(payload, '\$.t') = 'call' "
            "AND (json_extract(payload, '\$.call') = ? "
            "OR json_extract(payload, '\$.g') = ?) END",
            [d, s.call, s.group],
          );
        }
      }
      for (final d in to) {
        _queue(d, {'t': 'call', ...s.toJson()}, ack: false, first: true);
      }
    });
    _pumpSoon();
  }

  /// A relay that can pass on a call with [contact] if there is no direct path:
  /// one of this phone's own, or else one of theirs. Most relays do not do this.
  Future<Forward?> forward(String contact) async {
    if (_closed) return null;
    final c = db.select('SELECT relays FROM contacts WHERE id = ?', [
      contact,
    ]).firstOrNull;
    final theirs = c == null
        ? const <String>[]
        : (jsonDecode(c['relays'] as String) as List).cast<String>();
    return pool.forward({...relays, ...theirs}.toList());
  }

  /// Writes a line about a call into the chat. A missed one counts as unread.
  /// [missedFrom] is who called. A missed [call] has the same line on every
  /// device of this user, so that it can be seen on any of them.
  Future<void> logCall(
    String chat,
    String text, {
    String? missedFrom,
    String? call,
  }) =>
      _tx(() {
        final id = _logCall(chat, text, missedFrom, call);
        return id == null ? null : message(id);
      }).then((m) {
        if (missedFrom != null && m != null && !_closed) _incoming.add(m);
      });

  String? _logCall(String chat, String text, String? missedFrom, String? call) {
    final missed = missedFrom != null;
    final timer = this.chat(chat)?.timer;
    if (timer == null) return null;
    final id = missed && call != null ? call : _newId();
    final seen = db.select('SELECT 1 FROM seen WHERE id = ?', [
      'seen:$id',
    ]).isNotEmpty;
    if (message(id) != null) return null;
    db.execute(
      'INSERT INTO messages(id, chat, sender, kind, body, at, status, unread, timer, expires) '
      "VALUES(?,?,?,'note',?,?,3,?,?,?)",
      [
        id,
        chat,
        missedFrom ?? '',
        safe.sealText('body $id', text),
        _now,
        missed && !seen ? 1 : 0,
        timer,
        // A missed call starts disappearing once it has been seen.
        timer > 0 && (!missed || seen) ? _now + timer * 1000 : null,
      ],
    );
    return seen ? null : id;
  }

  void _note(String chat, String text) {
    final id = _newId();
    db.execute(
      'INSERT INTO messages(id, chat, sender, kind, body, at, status) '
      "VALUES(?,?,'','note',?,?,3)",
      [id, chat, safe.sealText('body $id', text), _now],
    );
  }

  void _noteGroupChange(Group before, Group after) {
    if (before.name != after.name) {
      _note(after.id, 'The group is now called ${after.name}');
    }
    for (final m in after.members.entries) {
      if (!before.members.containsKey(m.key)) {
        _note(after.id, '${m.key == me ? 'You' : m.value} joined');
      }
    }
    for (final m in before.members.entries) {
      if (!after.members.containsKey(m.key)) {
        _note(after.id, '${m.key == me ? 'You' : m.value} left');
      }
    }
  }

  // --- outgoing delivery ---------------------------------------------------

  /// Adds a payload to the outbox. People without a session yet, such as a
  /// group member still being introduced, are served once they have one.
  ///
  /// A [held] row waits until its attachment has been stored on a relay.
  void _queue(
    String contact,
    Json payload, {
    String? pid,
    String? msg,
    bool ack = true,
    bool first = false,
    bool held = false,
  }) {
    if (this.contact(contact) == null) {
      // A placeholder row lets messages wait for the introduction.
      db.execute(
        "INSERT INTO contacts(id, name, relays, hidden, owner) VALUES(?,?,'[]',1,?)",
        [contact, _groupName(contact), contact],
      );
    }
    final own = pid ?? _newId();
    final type = payload['t'] as String;
    final text = jsonEncode(payload);
    final inner = payload['p'];
    final private =
        isPrivate(type) ||
        type == 'fwd' && isPrivate((inner as Json)['t'] as String);
    db.execute(
      'INSERT INTO outbox(contact, pid, payload, closed, msg, ack, early, due, created) VALUES(?,?,?,?,?,?,?,?,?)',
      [
        contact,
        own,
        private ? safe.sealText('out $contact $own', text) : text,
        private ? 1 : 0,
        msg,
        ack ? 1 : 0,
        _earlyTypes.contains(type) ? 1 : 0,
        held
            ? heldDue
            : first
            ? 0
            : 1,
        _now,
      ],
    );
  }

  String _groupName(String id) {
    for (final r in db.select('SELECT members FROM groups')) {
      final n = (jsonDecode(r['members'] as String) as Map)[id];
      if (n != null) return n as String;
    }
    return 'Unnamed';
  }

  void _pumpSoon([Duration delay = Duration.zero]) {
    if (_closed) return;
    if (_pumping) {
      _pumpAgain = true;
      return;
    }
    _pumpTimer?.cancel();
    _pumpTimer = Timer(delay, () => _pumpWork = _pump());
  }

  Future<void> _pump() async {
    _pumping = true;
    try {
      do {
        _pumpAgain = false;
        final rows = db.select(
          'SELECT o.contact FROM outbox o JOIN contacts c ON c.id = o.contact '
          'WHERE c.send_box IS NOT NULL AND o.due <= ? AND $_canGo GROUP BY o.contact',
          [_now],
        );
        await Future.wait([
          for (final r in rows) _pumpContact(r['contact'] as String),
        ]);
      } while (_pumpAgain && !_closed);
    } catch (e, st) {
      // Rows stay in the outbox and are tried again below.
      if (!_closed) onError?.call(e, st);
    } finally {
      _pumping = false;
    }
    if (_closed) return;
    final next =
        db
                .select(
                  'SELECT min(o.due) d FROM outbox o JOIN contacts c ON c.id = o.contact '
                  'WHERE c.send_box IS NOT NULL AND $_canGo',
                )
                .first['d']
            as int?;
    if (next != null) {
      _pumpSoon(Duration(milliseconds: (next - _now).clamp(250, 3600000)));
    }
  }

  // Static so that the closure sent to the isolate captures only its inputs.
  static Future<NostrEvent> _wrapAway(String sealed, String box) =>
      Isolate.run(() => wrap(sealed, box));

  Future<void> _pumpContact(String id) async {
    while (!_closed) {
      final job = await _tx(() => _sealNext(id));
      if (job == null) return;
      final (row, sealed, box, relays) = job;
      final event = await _wrapAway(sealed, box);
      final ok =
          await links.deliver(id, event) || await pool.publish(relays, event);
      if (_closed) return;
      await _tx(() => _afterPublish(row, ok));
      if (!ok) return;
    }
  }

  Future<(int, String, String, List<String>)?> _sealNext(String id) async {
    final c = db.select('SELECT * FROM contacts WHERE id = ?', [
      id,
    ]).firstOrNull;
    final row = db.select(
      'SELECT * FROM outbox o WHERE contact = ? AND due <= ? AND $_canGo '
      'ORDER BY due > 0, id LIMIT 1',
      [id, _now],
    ).firstOrNull;
    if (c == null || c['send_box'] == null || row == null) return null;
    if (row['msg'] != null &&
        (c['owner'] == me ||
            db.select('SELECT 1 FROM messages WHERE id = ? AND chat = ?', [
              row['msg'],
              c['owner'],
            ]).isNotEmpty)) {
      links.reach(id);
    }
    // Setting up the connection must not wait for itself.
    if ((row['due'] as int) > 0 && links._holds(id)) return null;
    var sealed = row['sealed'] as String?;
    if (sealed == null) {
      final text = row['closed'] == 0
          ? row['payload'] as String
          : safe.openText('out $id ${row['pid']}', row['payload']);
      // Locked just now.
      if (text == null) return null;
      sealed = await _sealRow(id, row['id'] as int, row['pid'] as String, text);
    }
    return (
      row['id'] as int,
      sealed,
      c['send_box'] as String,
      (jsonDecode(c['relays'] as String) as List).cast<String>(),
    );
  }

  Future<String> _sealRow(String to, int rowId, String pid, String text) async {
    final payload = {...jsonDecode(text) as Json, 'i': pid};
    final m = await SessionCipher.fromStore(
      _signal,
      SqlSignalStore.address(to),
    ).encrypt(utf8.encode(jsonEncode(payload)));
    final sealed = jsonEncode({'s': _now, ..._addLayer(to, m)});
    // A retry must reuse this ciphertext instead of stepping the ratchet.
    db.execute('UPDATE outbox SET sealed = ? WHERE id = ?', [sealed, rowId]);
    return sealed;
  }

  void _afterPublish(int rowId, bool ok) {
    final row = db.select('SELECT * FROM outbox WHERE id = ?', [
      rowId,
    ]).firstOrNull;
    if (row == null) return;
    if (!ok) {
      final tries = (row['tries'] as int) + 1;
      final wait = min(300, 2 << min(tries, 9));
      // A due time in the past keeps "first" rows first.
      db.execute(
        'UPDATE outbox SET tries = ?, due = ? WHERE contact = ? AND due <= ?',
        [tries, _now + wait * 1000, row['contact'], _now],
      );
      return;
    }
    if (row['msg'] != null) {
      _raiseReceipt(
        row['msg'] as String,
        _ownerOf(row['contact'] as String),
        Delivery.sent,
      );
    }
    final sends = (row['sends'] as int) + 1;
    if (row['ack'] == 0 || sends >= 6) {
      db.execute('DELETE FROM outbox WHERE id = ?', [rowId]);
    } else {
      // Send again later, freshly encrypted, unless it is acknowledged first.
      db.execute(
        'UPDATE outbox SET sealed = NULL, tries = 0, sends = ?, due = ? WHERE id = ?',
        [
          sends,
          _now + const Duration(hours: 12).inMilliseconds * (1 << sends),
          rowId,
        ],
      );
    }
  }

  void _raiseReceipt(String msg, String contact, Delivery to) {
    db.execute(
      'UPDATE receipts SET status = ? WHERE msg = ? AND contact = ? AND status < ?',
      [to.index, msg, contact, to.index],
    );
    // A group message counts as read only once everyone has read it.
    db.execute(
      'UPDATE messages SET status = max(status, '
      'coalesce((SELECT min(status) FROM receipts WHERE msg = ?), 0)) WHERE id = ?',
      [msg, msg],
    );
  }

  // --- quantum resistant layer ---------------------------------------------

  /// These set up the layer or say nothing, so they may travel without it.
  static const _earlyTypes = {'hello', 'ack', 'ask'};

  /// Everything else waits until the layer exists.
  ///
  /// While locked, what somebody wrote waits as well, unless it was already
  /// encrypted for its way.
  String get _canGo =>
      '(o.early = 1 OR EXISTS(SELECT 1 FROM epochs e WHERE e.contact = o.contact))'
      '${safe.locked ? ' AND (o.closed = 0 OR o.sealed IS NOT NULL)' : ''}';

  /// Keys are replaced this often, so that one stolen from a phone opens only
  /// a limited part of what somebody may have recorded.
  static const epochLife = Duration(days: 7);
  static const epochMessages = 500;

  /// Whether messages to this contact have both layers. Nothing the user writes
  /// is sent before that.
  bool isQuantumSafe(String contact) =>
      [contact, ...devicesOf(contact)].any((d) => _epoch(d) != null);

  Row? _epoch(String contact) => db.select(
    'SELECT * FROM epochs WHERE contact = ? ORDER BY n DESC LIMIT 1',
    [contact],
  ).firstOrNull;

  Uint8List? _epochKey(String contact, String id) =>
      db.select('SELECT key FROM epochs WHERE contact = ? AND id = ?', [
            contact,
            id,
          ]).firstOrNull?['key']
          as Uint8List?;

  /// A new public key for [contact] to answer, as message fields.
  Json _newAsk(String contact) {
    final (pub, priv) = Quantum.generate();
    final base = _epoch(contact)?['id'] as String? ?? '';
    db.execute('INSERT OR REPLACE INTO asks VALUES(?,?,?,?,?,?)', [
      contact,
      Quantum.idOf(pub),
      pub,
      priv,
      base,
      _now,
    ]);
    return {'kem': base64.encode(pub), 'base': base};
  }

  void _ask(String contact) =>
      _queue(contact, {'t': 'ask', ..._newAsk(contact)});

  /// Covers chats from before this layer existed, and a question that went to
  /// a phone which did not understand it yet.
  void _askWhereMissing() {
    for (final c in db.select(
      '''
      SELECT id FROM contacts c WHERE send_box IS NOT NULL
        AND NOT EXISTS(SELECT 1 FROM epochs WHERE contact = c.id)
        AND NOT EXISTS(SELECT 1 FROM asks WHERE contact = c.id AND asked > ?)''',
      [_now - const Duration(days: 1).inMilliseconds],
    )) {
      _ask(c['id'] as String);
    }
  }

  /// Answers a public key with a secret that only its owner can recover. The
  /// answer travels with the messages that use it.
  void _answer(String contact, Json p) {
    final pub = base64.decode(p['kem'] as String);
    final kid = Quantum.idOf(pub);
    if (db.select('SELECT 1 FROM epochs WHERE contact = ? AND kid = ?', [
      contact,
      kid,
    ]).isNotEmpty) {
      return;
    }
    final baseKey = _epochKey(contact, p['base'] as String);
    final (ct, shared) = Quantum.encapsulate(pub);
    db.execute(
      'INSERT INTO epochs(contact, id, key, ct, kid, base, created) VALUES(?,?,?,?,?,?,?)',
      [
        contact,
        Quantum.idOf(ct),
        Quantum.epochKey(
          shared: shared,
          base: baseKey,
          asker: contact,
          answerer: self,
          pub: pub,
          ct: ct,
        ),
        ct,
        kid,
        baseKey == null ? '' : p['base'],
        _now,
      ],
    );
  }

  static String _context(String epoch, String from, String to) =>
      'burrow pq 1|$epoch|$from|$to';

  /// Puts the second layer around a Signal message, once there is a key.
  Json _addLayer(String contact, CiphertextMessage m) {
    final e = _epoch(contact);
    if (e == null) {
      return {'k': m.getType(), 'c': base64.encode(m.serialize())};
    }
    final id = e['id'] as String;
    db.execute('UPDATE epochs SET used = used + 1 WHERE n = ?', [e['n']]);
    if (((e['used'] as int) >= epochMessages ||
            _now - (e['created'] as int) > epochLife.inMilliseconds) &&
        db.select('SELECT 1 FROM asks WHERE contact = ?', [contact]).isEmpty) {
      _ask(contact);
    }
    final ct = e['ct'] as Uint8List?;
    return {
      'q': id,
      if (ct != null) ...{
        'ct': base64.encode(ct),
        'kid': e['kid'],
        'base': e['base'],
      },
      'c': base64.encode(
        Quantum.seal(e['key'] as Uint8List, _context(id, self, contact), [
          m.getType(),
          ...m.serialize(),
        ]),
      ),
    };
  }

  /// Takes the second layer off. Runs inside the transaction that also opens
  /// the Signal message, so a forgery leaves no trace here.
  (int, Uint8List) _removeLayer(String contact, Json env) {
    final id = env['q'] as String;
    var key = _epochKey(contact, id);
    if (key == null) {
      final ask = db.select('SELECT * FROM asks WHERE contact = ?', [
        contact,
      ]).firstOrNull;
      final base = env['base'];
      if (ask == null ||
          env['kid'] != ask['kid'] ||
          (base != '' && base != ask['base'])) {
        throw const FormatException('unknown epoch');
      }
      final ct = base64.decode(env['ct'] as String);
      if (Quantum.idOf(ct) != id) throw const FormatException('bad epoch');
      key = Quantum.epochKey(
        shared: Quantum.decapsulate(ask['priv'] as Uint8List, ct),
        base: base == '' ? null : _epochKey(contact, base as String),
        asker: self,
        answerer: contact,
        pub: ask['pub'] as Uint8List,
        ct: ct,
      );
      db.execute(
        'INSERT INTO epochs(contact, id, key, kid, base, created) VALUES(?,?,?,?,?,?)',
        [contact, id, key, env['kid'], base, _now],
      );
      db.execute('DELETE FROM asks WHERE contact = ?', [contact]);
    }
    final plain = Quantum.open(
      key,
      _context(id, contact, self),
      base64.decode(env['c'] as String),
    );
    // They have the key, so the encapsulation need not be repeated.
    db.execute('UPDATE epochs SET ct = NULL WHERE contact = ? AND id = ?', [
      contact,
      id,
    ]);
    return (plain[0], plain.sublist(1));
  }

  /// Forgets keys that nothing still on its way can need.
  void _retireEpochs(int now) {
    final late = now - const Duration(days: 15).inMilliseconds;
    db.execute(
      '''DELETE FROM epochs WHERE EXISTS(SELECT 1 FROM epochs e
         WHERE e.contact = epochs.contact AND e.n > epochs.n AND e.created < ?)''',
      [late],
    );
    // An unanswered question must not stop a new one for ever.
    db.execute(
      'DELETE FROM asks WHERE asked < ? AND EXISTS('
      'SELECT 1 FROM epochs e WHERE e.contact = asks.contact)',
      [late],
    );
    _askWhereMissing();
  }

  // --- attachments ---------------------------------------------------------

  /// Stores attachments on the relays their recipients already collect from, so
  /// that receiving one never makes a phone contact a relay chosen by somebody
  /// else. Returns whether something is left to try again.
  Future<bool> _uploadAll() async {
    // Unlocking tries again.
    if (safe.locked) return false;
    await _offerDirectly();
    var left = false;
    for (final msg in _toUpload(large: false)) {
      if (_closed) return false;
      if (!await _upload(msg)) left = true;
    }
    return left;
  }

  Future<bool> _upload(String msg) async {
    final m = db.select('SELECT box, sym, data FROM media WHERE msg = ?', [
      msg,
    ]).firstOrNull;
    if (m == null) return true;
    final data = safe.openBlob('data $msg', m['data']);
    final sym = safe.openBlob('sym $msg', m['sym']);
    if (data == null || sym == null) return false;
    final box = m['box'] as String;
    final waiting = <String, List<String>>{};
    for (final c in _needRelays(msg).entries) {
      for (final url in c.value) {
        (waiting[url] ??= []).add(c.key);
      }
    }
    // Relays move through the pieces together, so each is sealed only once.
    final sealed = <int, Future<NostrEvent>>{};
    final released = <String>{};
    await Future.wait([
      for (final e in waiting.entries)
        () async {
          final url = e.key;
          var done =
              db.select(
                    'SELECT done FROM uploads WHERE msg = ? AND relay = ?',
                    [msg, url],
                  ).firstOrNull?['done']
                  as int? ??
              0;
          while (done < pieceCount(data.length)) {
            final event = await (sealed[done] ??= _sealAway(
              Uint8List.fromList(pieceOf(data, done)),
              box,
              sym,
            ));
            if (_closed || !await pool.publish([url], event) || _closed) return;
            done++;
            final kept = await _tx(() {
              // The message may have been deleted meanwhile.
              if (db.select('SELECT 1 FROM media WHERE msg = ?', [
                msg,
              ]).isEmpty) {
                return false;
              }
              db.execute('INSERT OR REPLACE INTO uploads VALUES(?,?,?)', [
                msg,
                url,
                done,
              ]);
              return true;
            });
            if (!kept) return;
          }
          if (_closed) return;
          // One relay with every piece is enough to let the message go.
          await _tx(() {
            for (final c in e.value) {
              _onRelay(msg, c);
            }
          });
          released.addAll(e.value);
          _pumpSoon();
        }(),
    ]);
    return waiting.values.expand((c) => c).every(released.contains);
  }

  static Future<NostrEvent> _sealAway(
    Uint8List piece,
    String box,
    Uint8List sym,
  ) => Isolate.run(() => sealPiece(piece, box, sym));

  /// Collects attachments that have been announced but not fetched yet.
  Future<bool> _collectAll() async {
    if (safe.locked) return false;
    final rows = db.select(
      'SELECT m.msg FROM media m JOIN messages x ON x.id = m.msg '
      'WHERE m.root IS NULL AND m.state = ? ORDER BY m.tries, x.at DESC',
      [MediaState.loading.index],
    );
    var left = false;
    for (final r in rows) {
      if (_closed) return false;
      if (!await _collect(r['msg'] as String)) left = true;
    }
    return left;
  }

  Future<bool> _collect(String msg) async {
    final m = db.select(
      'SELECT m.hashes, m.box, m.box_priv, m.sym, x.at, x.sender FROM media m '
      'JOIN messages x ON x.id = m.msg WHERE m.msg = ?',
      [msg],
    ).firstOrNull;
    if (m == null) return true;
    final media = _media(msg);
    final priv = safe.openText('box_priv $msg', m['box_priv']);
    final sym = safe.openBlob('sym $msg', m['sym']);
    if (media == null || priv == null || sym == null) return false;
    final hashes = m['hashes'] as Uint8List;
    final box = NostrKey(priv, m['box'] as String);
    final count = pieceCount(media.size);
    final parts = <int, Uint8List>{};
    var asked = 0;
    final from = m['sender'] as String;
    final near = await links.fetchFrom(from, msg, 0);
    if (near != null) {
      parts.addAll(await _openAway(near, box.priv, sym, hashes));
    }
    for (final url in _homeRelays) {
      if (parts.length == count) break;
      if (_closed) return false;
      final events = await pool.collect(url, box);
      if (events == null) continue;
      asked++;
      if (events.isEmpty) continue;
      parts.addAll(await _openAway(events, box.priv, sym, hashes));
    }
    if (_closed) return false;
    if (parts.length == count) {
      final data = Uint8List.fromList([
        for (var i = 0; i < count; i++) ...parts[i]!,
      ]);
      final good = data.length == media.size && _looksRight(media, data);
      await _tx(
        () => db.execute(
          'UPDATE media SET data = ?, state = ?, box_priv = NULL WHERE msg = ?',
          [
            good ? safe.seal('data $msg', data) : null,
            (good ? MediaState.ready : MediaState.gone).index,
            msg,
          ],
        ),
      );
      links.got(from, msg);
      return true;
    }
    // Relays drop the pieces after a while. Only give up once every relay
    // has answered, since being offline proves nothing.
    final old =
        _now - (m['at'] as int) > relayRetention.inMilliseconds &&
        asked == _homeRelays.length;
    await _tx(
      () => db.execute(
        old
            ? 'UPDATE media SET state = 2, box_priv = NULL WHERE msg = ?'
            : 'UPDATE media SET tries = tries + 1 WHERE msg = ?',
        [msg],
      ),
    );
    return old;
  }

  static Future<Map<int, Uint8List>> _openAway(
    List<NostrEvent> events,
    String priv,
    Uint8List sym,
    Uint8List hashes,
  ) => Isolate.run(() => openPieces(events, priv, sym, hashes));

  void _addIncomingMedia(String msg, Json j) {
    final media = Media.fromJson(j);
    if (media.isLarge) return _addIncomingLarge(msg, media, j);
    final hashes = base64.decode(j['sha'] as String);
    final key = j['key'] as String;
    final sym = base64.decode(j['sym'] as String);
    if (hashes.length != pieceCount(media.size) * 32 ||
        sym.length != 32 ||
        !isKeyHex(key)) {
      throw const FormatException('bad media');
    }
    db.execute(
      'INSERT INTO media(msg, info, hashes, box, box_priv, sym, state) VALUES(?,?,?,?,?,?,?)',
      [
        msg,
        safe.sealText('info $msg', jsonEncode(media.toJson())),
        hashes,
        NostrKey.fromPrivate(key).pub,
        safe.sealText('box_priv $msg', key),
        safe.seal('sym $msg', sym),
        MediaState.loading.index,
      ],
    );
  }

  // --- incoming ------------------------------------------------------------

  /// Where this phone collects its mail, including relays it recently left.
  List<String> get _homeRelays => {
    ...relays,
    for (final r in db.select("SELECT k FROM kv WHERE k LIKE 'old:%'"))
      (r['k'] as String).substring(4),
  }.toList();

  void _listen() {
    if (_closed) return;
    pool.listen(_homeRelays, [
      for (final r in db.select('SELECT pub, priv FROM mailboxes'))
        NostrKey(r['priv'] as String, r['pub'] as String),
    ]);
  }

  int _since(String relay) {
    final last = int.tryParse(db.get('sync:$relay') ?? '');
    // Look back past the timestamp jitter, with a day to spare for clocks.
    return last == null ? 0 : last - const Duration(days: 3).inSeconds;
  }

  Future<void> _onEvents(String relay, List<NostrEvent> events) async {
    final jobs = <(NostrEvent, String)>[];
    for (final e in events) {
      final box = e.tag('p');
      if (e.kind != giftWrapKind || box == null || !e.idIsValid) continue;
      if (db.select('SELECT 1 FROM seen WHERE id = ?', [e.id]).isNotEmpty) {
        continue;
      }
      final priv = db.select('SELECT priv FROM mailboxes WHERE pub = ?', [
        box,
      ]).firstOrNull;
      if (priv != null) jobs.add((e, priv['priv'] as String));
    }
    if (jobs.isEmpty) return;
    onMail?.call();
    final opened = await _unwrapAll(jobs);
    // Stored events carry jittered times, so order by the sealed one.
    opened.sort((a, b) => a.$3.compareTo(b.$3));
    for (final (id, box, _, env) in opened) {
      final fresh = <Message>[];
      _heardCalls.clear();
      _heardLinks.clear();
      var mailChanged = false;
      try {
        if (_closed) return;
        await _tx(() async {
          // Another relay may have delivered the same event meanwhile.
          if (db.select('SELECT 1 FROM seen WHERE id = ?', [id]).isNotEmpty) {
            return;
          }
          mailChanged = await _receive(box, env, fresh);
          _markSeen(id);
        });
      } catch (_) {
        // Forged, replayed or damaged. The transaction was rolled back.
        _heardCalls.clear();
        _heardLinks.clear();
        if (_closed) return;
        await _tx(() => _markSeen(id));
      }
      if (_closed) return;
      if (db.get('unlinked') != null) return onUnlinked?.call();
      if (mailChanged) _listen();
      fresh.forEach(_incoming.add);
      _heardCalls.forEach(_calls.add);
      for (final (contact, p) in _heardLinks.toList()) {
        links._signalled(contact, p);
      }
    }
    _pumpSoon();
    // Someone may have become reachable who an attachment is waiting for.
    _uploadSoon();
  }

  void _markSeen(String id) =>
      db.execute('INSERT OR IGNORE INTO seen VALUES(?,?)', [id, _now]);

  static Future<List<(String, String, int, Json)>> _unwrapAll(
    List<(NostrEvent, String)> jobs,
  ) => Isolate.run(() {
    final out = <(String, String, int, Json)>[];
    for (final (e, priv) in jobs) {
      try {
        final j = jsonDecode(unwrap(e, priv)) as Json;
        out.add((e.id, e.tag('p')!, j['s'] as int, j));
      } catch (_) {
        // Not addressed to us or malformed.
      }
    }
    return out;
  });

  /// Returns whether the set of mailboxes changed.
  Future<bool> _receive(String boxPub, Json env, List<Message> fresh) async {
    final box = db.select('SELECT * FROM mailboxes WHERE pub = ?', [
      boxPub,
    ]).firstOrNull;
    if (box == null) return false;
    var from = box['contact'] as String?;
    final int kind;
    final Uint8List body;
    if (env['q'] != null) {
      if (from == null) throw const FormatException('no session');
      (kind, body) = _removeLayer(from, env);
    } else {
      kind = env['k'] as int;
      body = base64.decode(env['c'] as String);
    }
    final Uint8List plain;
    if (kind == CiphertextMessage.prekeyType) {
      final m = PreKeySignalMessage(body);
      final sender = SqlSignalStore.idOf(m.getIdentityKey());
      final allowed = from ?? box['expected'] as String?;
      if (sender == self || (allowed != null && sender != allowed)) {
        throw const FormatException('wrong sender for this mailbox');
      }
      // Checked here because the library reports a missing prekey through an
      // unawaited future, which would surface as an uncaught error.
      final session = await _signal.loadSession(SqlSignalStore.address(sender));
      final replay = session.hasSessionState(
        m.getMessageVersion(),
        m.getBaseKey().serialize(),
      );
      if (!replay &&
          (!m.getPreKeyId().isPresent ||
              m.getPreKeyId().value != box['prekey'] ||
              m.getSignedPreKeyId() != box['signed_prekey'] ||
              !await _signal.containsPreKey(m.getPreKeyId().value) ||
              !await _signal.containsSignedPreKey(m.getSignedPreKeyId()))) {
        throw const FormatException('invite already used');
      }
      plain = await _cipher(sender).decrypt(m);
      if (from == null) {
        final hidden = box['expected'] != null;
        var account = _ownerOf(sender);
        final first = jsonDecode(utf8.decode(plain)) as Json;
        if (first['t'] == 'hello' && first['list'] != null) {
          final list = DeviceList.fromJson(first['list'] as Json);
          if (!list.devices.containsKey(sender)) {
            throw const FormatException('not their device');
          }
          account = list.account;
          if (account != me) _addPeer(account, account, 'Unnamed');
          _applyList(list);
          if (!_isListed(account, sender)) {
            throw const FormatException('no longer their device');
          }
        }
        // Nobody joins this user's account through an invite.
        if (account == me && !hidden) throw const FormatException('own invite');
        _addPeer(sender, account, 'Unnamed');
        db.execute(
          'UPDATE mailboxes SET contact = ?, expires = NULL WHERE pub = ?',
          [sender, boxPub],
        );
        // The invite is spent. Without its keys the handshake cannot be redone.
        _burnPreKeys(box);
        if (!hidden) _unhide(account);
      }
      from = sender;
    } else {
      if (from == null) throw const FormatException('no session');
      plain = await _cipher(from)
          .decryptFromSignal(SignalMessage.fromSerialized(body));
    }
    final payload = jsonDecode(utf8.decode(plain)) as Json;
    final pid = payload['i'] as String;
    final account = _ownerOf(from);
    // A device that was removed only confirms that it heard so.
    if (account == '-' && payload['t'] != 'ack') return false;
    payload['d'] = from;
    if (payload['t'] != 'ack' && payload['t'] != 'read') {
      _queue(from, {
        't': 'ack',
        'ids': [pid],
        // Not yet true for what brings a list along.
        if (!_bringsList.contains(payload['t'])) 'dv': _revOf(account),
      }, ack: false);
      // The same on every way it can take here.
      final key = '$account:$pid';
      if (db.select('SELECT 1 FROM seen WHERE id = ?', [key]).isNotEmpty) {
        return false;
      }
      _markSeen(key);
    }
    _tellAgain(from, account, payload['dv']);
    await _passOn(account, payload);
    return _apply(account, payload, fresh);
  }

  SessionCipher _cipher(String id) =>
      SessionCipher.fromStore(_signal, SqlSignalStore.address(id));

  /// [from] is the account. The device is in the field `d`, and only matters for
  /// what concerns one connection.
  Future<bool> _apply(String from, Json p, List<Message> fresh) async {
    final own = from == me;
    final device = p['d'] as String? ?? from;
    final gid = p['g'] as String?;
    final type = p['t'] as String;
    if (gid != null && type != 'group') {
      final g = group(gid);
      final known = g != null && g.members.containsKey(from);
      if (!known && (g == null || g.active)) {
        // Messages can overtake the announcement of the group or of a new
        // member. Keep them until it arrives.
        final n = db.select('SELECT count(*) n FROM held WHERE contact = ?', [
          from,
        ]).first['n'];
        if ((n as int) < 200) {
          db.execute(
            'INSERT INTO held(grp, contact, payload, at) VALUES(?,?,?,?)',
            [gid, from, safe.sealText('held $from', jsonEncode(p)), _now],
          );
        }
        return false;
      }
      if (!known || !g.active) return false;
    }
    final chat = gid ?? (own ? p['to'] as String? ?? '' : from);
    if (own && _ownOnly.contains(type)) return _applyOwn(type, p, fresh);
    switch (type) {
      case 'hello':
        final box = p['box'] as String;
        final urls = _checkedRelays(p['relays']);
        if (!isKeyHex(box) || urls.isEmpty) {
          throw const FormatException('bad hello');
        }
        final isNew = db.select(
          'SELECT 1 FROM contacts WHERE owner = ? AND send_box IS NOT NULL',
          [from],
        ).isEmpty;
        db.execute(
          'UPDATE contacts SET send_box = ?, relays = ? WHERE id = ?',
          [box, jsonEncode(urls), device],
        );
        if (!own) {
          db.execute('UPDATE contacts SET name = ? WHERE id IN (?,?)', [
            cleanName(p['name'] as String),
            from,
            device,
          ]);
        }
        if (isNew && !own && this.chat(from) != null) {
          _note(from, '${nameOf(from)} accepted your invite');
        }
        if (p['kem'] != null) _answer(device, p);
        _sendPicture(device);
        if (p['list'] != null) _applyTheirList(from, p);
        if (_listOf(me)?.toJson() case final mine?) {
          _queue(device, {'t': 'devices', 'list': mine});
        }
        if (isNew && !own && this.chat(from) != null) _shareContact(from);
        await _meet();
        return true;
      case 'devices':
        _applyTheirList(from, p);
        await _meet();
        if (p['again'] == true) _askToMeet(from);
        return true;
      case 'carry':
        return _applyCarry(from, p);
      case 'profile':
        if (own) db.put('name', cleanName(p['name'] as String));
        db.execute('UPDATE contacts SET name = ? WHERE id = ?', [
          cleanName(p['name'] as String),
          from,
        ]);
      case 'ask':
        _answer(device, p);
      case 'picture':
        final version = p['v'] as int;
        final jpg = p['jpg'] == null ? null : base64.decode(p['jpg'] as String);
        if (jpg != null && !isPicture(jpg)) {
          throw const FormatException('bad picture');
        }
        final newer = db.select(
          'SELECT 1 FROM pictures WHERE id = ? AND version >= ?',
          [from, version],
        );
        if (newer.isEmpty) _storePicture(from, jpg, version);
      case 'relays':
        final urls = _checkedRelays(p['relays']);
        if (urls.isNotEmpty) {
          db.execute('UPDATE contacts SET relays = ? WHERE id = ?', [
            jsonEncode(urls),
            device,
          ]);
        }
      case 'ack' || 'read':
        for (final id in (p['ids'] as List).cast<String>()) {
          if (type == 'ack') {
            db.execute('DELETE FROM outbox WHERE contact = ? AND pid = ?', [
              device,
              id,
            ]);
          }
          if (own) continue;
          final before = _statusOf(id);
          _raiseReceipt(
            id,
            from,
            type == 'ack' ? Delivery.delivered : Delivery.read,
          );
          // Confirmations go to the device that sent it, so it tells the others.
          if (type == 'ack' &&
              before < Delivery.delivered.index &&
              _statusOf(id) >= Delivery.delivered.index) {
            _send(me, {'t': 'state', 'm': id}, ack: false);
          }
        }
      case 'msg':
        final body = p['body'] as String;
        final media = p['media'] as Json?;
        if ((body.isEmpty && media == null) ||
            utf8.encode(body).length > maxTextBytes) {
          throw const FormatException('bad message');
        }
        final id = p['i'] as String;
        if (db.select('SELECT 1 FROM seen WHERE id = ?', [
          'del:$from:$id',
        ]).isNotEmpty) {
          return false;
        }
        if (gid == null) {
          if (chat.isEmpty || chat == me) {
            throw const FormatException('bad chat');
          }
          if (own) _addPeer(chat, chat, _groupName(chat));
          _unhide(chat);
        }
        final at = min(p['at'] as int, _now), timer = _timer(p['timer'] ?? 0);
        // Read on another device before it arrived here.
        final seen =
            own ||
            db.select('SELECT 1 FROM seen WHERE id = ?', [
              'seen:$id',
            ]).isNotEmpty;
        db.execute(
          'INSERT OR IGNORE INTO messages(id, chat, sender, kind, body, reply_to, at, timer, '
          'unread, status, expires) VALUES(?,?,?,?,?,?,?,?,?,?,?)',
          [
            id,
            chat,
            from,
            media == null ? 'text' : 'media',
            safe.sealText('body $id', body),
            p['re'] as String?,
            at,
            timer,
            seen ? 0 : 1,
            own ? Delivery.sent.index : 0,
            seen && timer > 0 ? (own ? at : _now) + timer * 1000 : null,
          ],
        );
        if (db.updatedRows == 0) return false;
        if (own) {
          for (final c in gid == null ? [chat] : group(gid)!.members.keys) {
            if (c == me) continue;
            db.execute('INSERT INTO receipts VALUES(?,?,?)', [
              id,
              c,
              Delivery.sent.index,
            ]);
          }
        }
        if (media != null) {
          _addIncomingMedia(id, media);
          _collectSoon();
        }
        if (!seen) fresh.add(message(id)!);
      case 'call':
        // Only people in the chat list can call, not strangers from a group.
        // In a group call, everyone in the group can.
        if (gid == null &&
            (own ||
                this.chat(from) == null ||
                db.select(
                  'SELECT 1 FROM contacts WHERE id = ? AND hidden = 0',
                  [from],
                ).isEmpty)) {
          return false;
        }
        final s = CallSignal.fromJson(from, p, device: device);
        final late = _now - s.at > callLife.inMilliseconds;
        if (late && (s.step == CallStep.start || s.step == CallStep.offer)) {
          // Without its start, a late offer inside a group call means nothing.
          if (own || gid != null && s.step == CallStep.offer) return false;
          final id = _logCall(
            chat,
            gid == null
                ? 'Missed voice call'
                : 'Missed group call from ${nameOf(from, inGroup: group(gid))}',
            from,
            s.call,
          );
          if (id != null) fresh.add(message(id)!);
        } else {
          _heardCalls.add(s);
        }
      case 'link':
        final sdp = p['sdp'] as String?;
        if (p['id'] is! String || (sdp != null && sdp.length > 16000)) {
          throw const FormatException('bad link');
        }
        if (gid == null && _now - (p['at'] as int) < callLife.inMilliseconds) {
          _heardLinks.add((device, p));
        }
      case 'react':
        final emoji = p['e'] as String?;
        final m = message(p['m'] as String);
        if (m != null &&
            m.chat == chat &&
            m.isLive &&
            (emoji == null || (emoji.isNotEmpty && emoji.length <= 16))) {
          _setReaction(m.id, from, emoji);
        }
      case 'del':
        final m = message(p['m'] as String);
        // The deletion can overtake its message, so remember it.
        if (m == null) _markSeen('del:$from:${p['m']}');
        if (m != null && m.chat == chat && m.sender == from) _markDeleted(m.id);
      case 'timer':
        if (gid != null && group(gid)!.admin != from) return false;
        if (this.chat(chat) != null) {
          _applyTimer(chat, _timer(p['s']), from);
        }
      case 'group':
        return _applyGroup(from, p, fresh);
      case 'leave' when own:
        db.execute('UPDATE groups SET active = 0 WHERE id = ?', [gid]);
        db.execute('DELETE FROM chats WHERE id = ?', [gid]);
      case 'leave':
        await _applyLeave(gid!, from);
      case 'intro':
        // A member asks the admin to pass an invite on to another member.
        final g = group(gid!)!;
        final to = p['to'] as String;
        if (g.admin == me && to != me && g.members.containsKey(to)) {
          _queue(to, {
            't': 'introduced',
            'g': gid,
            'from': from,
            'invite': p['invite'],
          });
        }
      case 'introduced':
        final g = group(gid!)!;
        final invite = Invite.parse(p['invite'] as String);
        if (g.admin == from &&
            invite.account == p['from'] &&
            invite.account != me &&
            !invite.isExpired &&
            g.members.containsKey(invite.account)) {
          await _acceptInvite(invite, hidden: true);
          return true;
        }
    }
    return false;
  }

  static const _bringsList = {'hello', 'devices', 'carry'};

  /// These only mean something between devices of the same user.
  static const _ownOnly = {
    'fwd', 'contact', 'forget', 'verified', 'prefs', 'names', 'seen', //
    'state', 'bye',
  };

  void _applyTheirList(String from, Json p) {
    final list = DeviceList.fromJson(p['list'] as Json);
    if (list.account != from) throw const FormatException('wrong list');
    _applyList(list);
  }

  int _statusOf(String msg) =>
      db.select('SELECT status FROM messages WHERE id = ?', [
            msg,
          ]).firstOrNull?['status']
          as int? ??
      9;

  static int _timer(Object? v) => (v as int).clamp(0, 4 * 604800);

  static List<String> _checkedRelays(Object? v) => (v as List)
      .take(Invite.maxRelays)
      .map((r) => normalizeRelay(r as String))
      .nonNulls
      .toList();

  Future<bool> _applyGroup(String from, Json p, List<Message> fresh) async {
    final gid = p['g'] as String;
    final rev = p['rev'] as int;
    final before = group(gid);
    // Only the person who created the group can change it.
    if (before != null && (before.admin != from || rev <= before.rev)) {
      return false;
    }
    if (contact(gid) != null || !RegExp(r'^[0-9a-f]{32}$').hasMatch(gid)) {
      throw const FormatException('bad group id');
    }
    final members = {
      for (final e in (p['members'] as Map).entries)
        e.key as String: cleanName(e.value as String),
    };
    if (members.length > maxGroup ||
        !members.keys.every(RegExp(r'^05[0-9a-f]{64}$').hasMatch)) {
      throw const FormatException('bad members');
    }
    if (!members.containsKey(me)) {
      if (before != null && before.active) {
        db.execute('UPDATE groups SET active = 0, rev = ? WHERE id = ?', [
          rev,
          gid,
        ]);
        if (chat(gid) != null) _note(gid, 'You are no longer in this group');
      }
      return false;
    }
    if (!members.containsKey(from)) throw const FormatException('no admin');
    // Someone who left stays out until the admin adds them again, which the
    // admin does with a member list they had dropped out of.
    db.execute(
      '''INSERT INTO groups VALUES(?,?,?,?,?,1) ON CONFLICT(id) DO UPDATE SET
         name = excluded.name, rev = excluded.rev, members = excluded.members, active = 1''',
      [gid, cleanName(p['name'] as String), from, rev, jsonEncode(members)],
    );
    final isNew = chat(gid) == null;
    _ensureChat(gid);
    db.execute('UPDATE chats SET timer = ? WHERE id = ?', [
      _timer(p['timer']),
      gid,
    ]);
    if (isNew || before == null) {
      _note(
        gid,
        from == me ? 'You created this group' : '${nameOf(from)} added you',
      );
    } else {
      _noteGroupChange(before, group(gid)!);
    }
    var changed = false;
    for (final m in members.keys) {
      // One side of each pair starts the introduction.
      if (m == me || self.compareTo(m) >= 0) continue;
      final has = db.select(
        'SELECT 1 FROM contacts WHERE id = ? AND send_box IS NOT NULL '
        'UNION SELECT 1 FROM mailboxes WHERE expected = ?',
        [m, m],
      );
      if (has.isNotEmpty) continue;
      final code = await _createInvite(
        expected: m,
        life: const Duration(days: 30),
      );
      _queue(p['d'] as String? ?? from, {
        't': 'intro',
        'g': gid,
        'to': m,
        'invite': code,
      });
      changed = true;
    }
    return await _replay(gid, fresh) || changed;
  }

  /// Applies what arrived for a group before it was known. That cannot be read
  /// while locked, so it then waits until the app is unlocked.
  Future<bool> _replay(String gid, List<Message> fresh) async {
    if (safe.locked) return false;
    var changed = false;
    final held = db.select('SELECT * FROM held WHERE grp = ? ORDER BY id', [
      gid,
    ]);
    db.execute('DELETE FROM held WHERE grp = ?', [gid]);
    for (final h in held) {
      final from = h['contact'] as String;
      final text = safe.openText('held $from', h['payload'])!;
      final again = await _apply(from, jsonDecode(text) as Json, fresh);
      changed = changed || again;
    }
    return changed;
  }

  Future<bool> _replayHeld(List<Message> fresh) async {
    var changed = false;
    for (final r in db.select(
      'SELECT DISTINCT grp FROM held WHERE grp IN (SELECT id FROM groups)',
    )) {
      if (await _replay(r['grp'] as String, fresh)) changed = true;
    }
    return changed;
  }

  Future<void> _applyLeave(String gid, String from) async {
    final g = group(gid)!;
    final members = {...g.members}..remove(from);
    db.execute('UPDATE groups SET members = ? WHERE id = ?', [
      jsonEncode(members),
      gid,
    ]);
    if (chat(gid) != null) _note(gid, '${g.members[from]} left');
    if (g.admin == me) {
      db.execute('UPDATE groups SET rev = rev + 1 WHERE id = ?', [gid]);
      _announce(group(gid)!, members.keys);
    }
    if (g.admin == from) {
      db.execute('UPDATE groups SET active = 0 WHERE id = ?', [gid]);
      if (chat(gid) != null) {
        _note(gid, 'This group is closed because its admin left');
      }
    }
  }
}

/// Runs [_job] one at a time, and again later while it reports unfinished work.
class _Worker {
  _Worker(this._job);

  final Future<bool> Function() _job;
  Future<void> work = Future.value();
  Timer? _timer;
  bool _busy = false, _again = false, _stopped = false;
  int _misses = 0;

  /// Something worked, so the next pause need not be longer.
  void progress() => _misses = 0;

  void soon([Duration delay = Duration.zero]) {
    if (_stopped) return;
    if (_busy) {
      _again = true;
      return;
    }
    _timer?.cancel();
    _timer = Timer(delay, () => work = _run());
  }

  Future<void> _run() async {
    _busy = true;
    var left = true;
    try {
      left = await _job();
    } catch (e, st) {
      if (!_stopped) Engine.onError?.call(e, st);
    }
    _busy = false;
    if (_stopped) return;
    if (_again) {
      _again = false;
      return soon();
    }
    if (!left) {
      _misses = 0;
      return;
    }
    soon(Duration(seconds: min(300, 2 << min(_misses++, 8))));
  }

  void stop() {
    _stopped = true;
    _timer?.cancel();
  }
}
