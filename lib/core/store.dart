import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:sqlite3/sqlite3.dart';

import 'media.dart';
import 'nostr.dart';
import 'safe.dart';

/// Opens the encrypted database. [key] is 32 random bytes held by the
/// platform keystore.
Database openEncrypted(String path, Uint8List key) {
  if (key.length != 32) throw ArgumentError('key must be 32 bytes');
  final db = sqlite3.open(path);
  try {
    // Plain SQLite silently ignores the key pragma, so check for the cipher.
    if (db.select('PRAGMA cipher').isEmpty) {
      throw StateError('This build of SQLite cannot encrypt. Refusing to run.');
    }
    db.execute("PRAGMA cipher = 'chacha20'");
    db.execute("PRAGMA key = \"raw:${toHex(key)}\"");
    db.execute('PRAGMA secure_delete = ON');
    db.execute('PRAGMA temp_store = MEMORY');
    db.execute('PRAGMA journal_mode = WAL');
    db.execute('PRAGMA foreign_keys = ON');
    _migrate(db);
    return db;
  } catch (_) {
    db.close();
    rethrow;
  }
}

/// What [_migrate] arrives at.
const schemaVersion = 8;

void _migrate(Database db) {
  if (db.userVersion > schemaVersion) {
    throw StateError('Made by a newer version of Supi.');
  }
  if (db.userVersion < 1) _createTables(db);
  if (db.userVersion < 2) _addMedia(db);
  if (db.userVersion < 3) _addPictures(db);
  if (db.userVersion < 4) _addQuantum(db);
  if (db.userVersion < 5) _addSafe(db);
  if (db.userVersion < 6) _addLarge(db);
  if (db.userVersion < 7) _addDirect(db);
  if (db.userVersion < 8) _addDevices(db);
}

void _addDevices(Database db) => db.execute('''
    BEGIN;
    -- A row in contacts is one device. Its owner is the account, which goes by
    -- the identity of its main device. A removed one of our own has the owner '-'.
    ALTER TABLE contacts ADD COLUMN owner TEXT NOT NULL DEFAULT '';
    UPDATE contacts SET owner = id;
    CREATE INDEX contacts_owner ON contacts(owner);
    -- The signed lists of accounts with more than one device.
    CREATE TABLE lists(
      account TEXT PRIMARY KEY, rev INTEGER NOT NULL, list TEXT NOT NULL);
    PRAGMA user_version = 8;
    COMMIT;
  ''');

void _addDirect(Database db) => db.execute('''
    BEGIN;
    -- Attachments whose message has left, while the recipient still fetches the
    -- contents from this phone.
    CREATE TABLE direct(
      msg TEXT NOT NULL REFERENCES media(msg) ON DELETE CASCADE,
      contact TEXT NOT NULL REFERENCES contacts(id) ON DELETE CASCADE,
      PRIMARY KEY(msg, contact));
    PRAGMA user_version = 7;
    COMMIT;
  ''');

void _addLarge(Database db) => db.execute('''
    BEGIN;
    -- Set for large attachments, see large.dart. Their sym is the seed.
    ALTER TABLE media ADD COLUMN root BLOB;
    -- Contents of large attachments, each piece sealed on its own. Written
    -- before the message exists, so nothing here refers to it.
    CREATE TABLE pieces(
      msg TEXT NOT NULL, n INTEGER NOT NULL, data BLOB NOT NULL,
      UNIQUE(msg, n));
    CREATE TRIGGER media_gone AFTER DELETE ON media BEGIN
      DELETE FROM pieces WHERE msg = old.msg;
    END;
    PRAGMA user_version = 6;
    COMMIT;
  ''');

void _createTables(Database db) {
  db.execute('''
    BEGIN;
    CREATE TABLE kv(k TEXT PRIMARY KEY, v TEXT NOT NULL);
    CREATE TABLE contacts(
      id TEXT PRIMARY KEY, name TEXT NOT NULL, send_box TEXT, relays TEXT NOT NULL,
      verified INTEGER NOT NULL DEFAULT 0, hidden INTEGER NOT NULL DEFAULT 0);
    -- An open invite is a mailbox without a contact.
    CREATE TABLE mailboxes(
      pub TEXT PRIMARY KEY, priv TEXT NOT NULL,
      contact TEXT REFERENCES contacts(id) ON DELETE CASCADE,
      expected TEXT, prekey INTEGER, signed_prekey INTEGER, expires INTEGER);
    CREATE TABLE sessions(addr TEXT PRIMARY KEY, record BLOB NOT NULL);
    CREATE TABLE prekeys(id INTEGER PRIMARY KEY, record BLOB NOT NULL);
    CREATE TABLE signed_prekeys(id INTEGER PRIMARY KEY, record BLOB NOT NULL);
    CREATE TABLE chats(
      id TEXT PRIMARY KEY, timer INTEGER NOT NULL DEFAULT 0,
      created INTEGER NOT NULL, draft TEXT NOT NULL DEFAULT '');
    CREATE TABLE groups(
      id TEXT PRIMARY KEY, name TEXT NOT NULL, admin TEXT NOT NULL,
      rev INTEGER NOT NULL, members TEXT NOT NULL, active INTEGER NOT NULL);
    CREATE TABLE messages(
      id TEXT PRIMARY KEY, chat TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
      sender TEXT NOT NULL, kind TEXT NOT NULL, body TEXT NOT NULL, reply_to TEXT,
      at INTEGER NOT NULL, status INTEGER NOT NULL DEFAULT 0,
      unread INTEGER NOT NULL DEFAULT 0, timer INTEGER NOT NULL DEFAULT 0, expires INTEGER);
    CREATE INDEX messages_chat ON messages(chat, at);
    CREATE INDEX messages_expires ON messages(expires) WHERE expires IS NOT NULL;
    CREATE TABLE reactions(
      msg TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
      sender TEXT NOT NULL, emoji TEXT NOT NULL, PRIMARY KEY(msg, sender));
    CREATE TABLE receipts(
      msg TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
      contact TEXT NOT NULL, status INTEGER NOT NULL, PRIMARY KEY(msg, contact));
    CREATE TABLE outbox(
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      contact TEXT NOT NULL REFERENCES contacts(id) ON DELETE CASCADE,
      pid TEXT NOT NULL, payload TEXT NOT NULL, sealed TEXT, msg TEXT,
      ack INTEGER NOT NULL, tries INTEGER NOT NULL DEFAULT 0, sends INTEGER NOT NULL DEFAULT 0,
      due INTEGER NOT NULL, created INTEGER NOT NULL);
    CREATE INDEX outbox_due ON outbox(due);
    CREATE TABLE held(
      id INTEGER PRIMARY KEY, grp TEXT NOT NULL, contact TEXT NOT NULL,
      payload TEXT NOT NULL, at INTEGER NOT NULL);
    CREATE TABLE seen(id TEXT PRIMARY KEY, at INTEGER NOT NULL) WITHOUT ROWID;
    PRAGMA user_version = 1;
    COMMIT;
  ''');
}

void _addMedia(Database db) => db.execute('''
    BEGIN;
    -- Kept inside the encrypted database, so that deleted and disappearing
    -- messages take their attachments with them.
    CREATE TABLE media(
      msg TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,
      info TEXT NOT NULL, hashes BLOB NOT NULL,
      -- The one-time mailbox. The private key is forgotten after collecting.
      box TEXT NOT NULL, box_priv TEXT,
      data BLOB, state INTEGER NOT NULL, tries INTEGER NOT NULL DEFAULT 0);
    CREATE INDEX media_state ON media(state);
    -- How many pieces each relay has stored.
    CREATE TABLE uploads(
      msg TEXT NOT NULL REFERENCES media(msg) ON DELETE CASCADE,
      relay TEXT NOT NULL, done INTEGER NOT NULL, PRIMARY KEY(msg, relay));
    PRAGMA user_version = 2;
    COMMIT;
  ''');

void _addPictures(Database db) => db.execute('''
    BEGIN;
    -- Profile pictures by identity, this user's included. Data is null after
    -- removal, and the version stops a late older picture from coming back.
    CREATE TABLE pictures(
      id TEXT PRIMARY KEY, data BLOB, version INTEGER NOT NULL);
    PRAGMA user_version = 3;
    COMMIT;
  ''');

void _addQuantum(Database db) {
  db.execute('''
    BEGIN;
    -- Keys of the quantum resistant layer, newest last. The encapsulation is
    -- sent along until the other side has shown that it received it.
    CREATE TABLE epochs(
      n INTEGER PRIMARY KEY AUTOINCREMENT,
      contact TEXT NOT NULL REFERENCES contacts(id) ON DELETE CASCADE,
      id TEXT NOT NULL, key BLOB NOT NULL, ct BLOB, kid TEXT NOT NULL,
      base TEXT NOT NULL, created INTEGER NOT NULL,
      used INTEGER NOT NULL DEFAULT 0, UNIQUE(contact, id));
    -- A public key that was sent out and not answered yet.
    CREATE TABLE asks(
      contact TEXT PRIMARY KEY REFERENCES contacts(id) ON DELETE CASCADE,
      kid TEXT NOT NULL, pub BLOB NOT NULL, priv BLOB NOT NULL,
      base TEXT NOT NULL, asked INTEGER NOT NULL);
    -- Early rows are what sets up the layer, so they cannot wait for it.
    ALTER TABLE outbox ADD COLUMN early INTEGER NOT NULL DEFAULT 0;
    UPDATE outbox SET sealed = NULL,
      early = json_extract(payload, '\$.t') IN ('hello', 'ack');
    ALTER TABLE media ADD COLUMN sym BLOB;
    -- Anything not collected yet was sealed the old way.
    UPDATE media SET state = 2, box_priv = NULL WHERE state = 1;
  ''');
  // Attachments on their way out are sealed and stored again.
  for (final r in db.select(
    'SELECT msg, data FROM media WHERE data IS NOT NULL '
    'AND msg IN (SELECT msg FROM outbox)',
  )) {
    final sym = randomBytes(32);
    final hashes = hashPieces(r['data'] as Uint8List);
    db.execute('UPDATE media SET sym = ?, hashes = ? WHERE msg = ?', [
      sym,
      hashes,
      r['msg'],
    ]);
    db.execute(
      "UPDATE outbox SET due = ?, payload = json_set(payload, '\$.media.sym', ?, '\$.media.sha', ?) "
      'WHERE msg = ?',
      [heldDue, base64.encode(sym), base64.encode(hashes), r['msg']],
    );
    db.execute('DELETE FROM uploads WHERE msg = ?', [r['msg']]);
  }
  db.execute('PRAGMA user_version = 4; COMMIT;');
}

/// Seals everything that people wrote or sent, see safe.dart.
void _addSafe(Database db) {
  final (pub, priv) = Safe.generate();
  db.execute('''
    BEGIN;
    CREATE TABLE pens(id BLOB PRIMARY KEY, box BLOB NOT NULL);
    -- Whether the payload is sealed. Rows that only keep things running are not,
    -- so that they can be sent while the app is locked.
    ALTER TABLE outbox ADD COLUMN closed INTEGER NOT NULL DEFAULT 0;
  ''');
  try {
    db.put('safe.pub', base64.encode(pub));
    db.put('safe.key', base64.encode(priv));
    final safe = Safe(db);
    void each(String table, String id, String column, String name) {
      final ids = db.select(
        "SELECT $id FROM $table WHERE $column IS NOT NULL AND $column != ''",
      );
      for (final r in ids) {
        final v = db.select('SELECT $column FROM $table WHERE $id = ?', [
          r[id],
        ]).first[column];
        final plain = v is Uint8List ? v : utf8.encode(v as String);
        db.execute('UPDATE $table SET $column = ? WHERE $id = ?', [
          safe.seal('$name ${r[id]}', plain),
          r[id],
        ]);
      }
    }

    each('messages', 'id', 'body', 'body');
    each('chats', 'id', 'draft', 'draft');
    for (final c in ['info', 'data', 'sym', 'box_priv']) {
      each('media', 'msg', c, c);
    }
    for (final r in db.select('SELECT * FROM reactions')) {
      db.execute(
        'UPDATE reactions SET emoji = ? WHERE msg = ? AND sender = ?',
        [
          safe.sealText(
            'emoji ${r['msg']} ${r['sender']}',
            r['emoji'] as String,
          ),
          r['msg'],
          r['sender'],
        ],
      );
    }
    for (final r in db.select('SELECT * FROM held')) {
      db.execute('UPDATE held SET payload = ? WHERE id = ?', [
        safe.sealText('held ${r['contact']}', r['payload'] as String),
        r['id'],
      ]);
    }
    for (final r in db.select('SELECT id, contact, pid, payload FROM outbox')) {
      final type = (jsonDecode(r['payload'] as String) as Map)['t'];
      if (!isPrivate(type as String)) continue;
      db.execute('UPDATE outbox SET closed = 1, payload = ? WHERE id = ?', [
        safe.sealText(
          'out ${r['contact']} ${r['pid']}',
          r['payload'] as String,
        ),
        r['id'],
      ]);
    }
    db.execute('PRAGMA user_version = 5; COMMIT;');
  } catch (_) {
    if (!db.autocommit) db.execute('ROLLBACK');
    rethrow;
  }
  // The log could still hold what was not sealed.
  db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
}

/// Whether an outgoing payload of this type says what somebody wrote.
bool isPrivate(String type) => type == 'msg' || type == 'react';

/// When outbox rows that wait for their attachment are due.
const heldDue = 1 << 52;

extension Kv on Database {
  String? get(String k) =>
      select('SELECT v FROM kv WHERE k = ?', [k]).firstOrNull?['v'] as String?;
  void put(String k, String v) =>
      execute('INSERT OR REPLACE INTO kv VALUES(?,?)', [k, v]);
}

/// Signal protocol state kept in the encrypted database. Addresses are identity
/// keys, so a contact's key can never change silently.
class SqlSignalStore extends SignalProtocolStore {
  SqlSignalStore(this.db)
    : _identity = IdentityKeyPair.fromSerialized(
        base64.decode(db.get('identity')!),
      ),
      _registration = int.parse(db.get('registration')!);

  final Database db;
  final IdentityKeyPair _identity;
  final int _registration;

  IdentityKey get identityPublic => _identity.getPublicKey();

  static String idOf(IdentityKey k) => toHex(k.serialize());
  static SignalProtocolAddress address(String id) =>
      SignalProtocolAddress(id, 1);

  @override
  Future<IdentityKeyPair> getIdentityKeyPair() async => _identity;
  @override
  Future<int> getLocalRegistrationId() async => _registration;
  @override
  Future<bool> saveIdentity(SignalProtocolAddress a, IdentityKey? k) async =>
      false;
  @override
  Future<bool> isTrustedIdentity(
    SignalProtocolAddress a,
    IdentityKey? k,
    Direction d,
  ) async => k != null && idOf(k) == a.getName();
  @override
  Future<IdentityKey?> getIdentity(SignalProtocolAddress a) async =>
      IdentityKey.fromBytes(fromHex(a.getName()), 0);

  Uint8List? _blob(String table, String col, Object key) =>
      db.select('SELECT record FROM $table WHERE $col = ?', [
            key,
          ]).firstOrNull?['record']
          as Uint8List?;

  @override
  Future<PreKeyRecord> loadPreKey(int id) async {
    final b = _blob('prekeys', 'id', id);
    if (b == null) throw InvalidKeyIdException('no prekey');
    return PreKeyRecord.fromBuffer(b);
  }

  @override
  Future<void> storePreKey(int id, PreKeyRecord r) async =>
      db.execute('INSERT INTO prekeys VALUES(?,?)', [id, r.serialize()]);
  @override
  Future<bool> containsPreKey(int id) async =>
      _blob('prekeys', 'id', id) != null;
  @override
  Future<void> removePreKey(int id) async =>
      db.execute('DELETE FROM prekeys WHERE id = ?', [id]);

  @override
  Future<SignedPreKeyRecord> loadSignedPreKey(int id) async {
    final b = _blob('signed_prekeys', 'id', id);
    if (b == null) throw InvalidKeyIdException('no signed prekey');
    return SignedPreKeyRecord.fromSerialized(b);
  }

  @override
  Future<List<SignedPreKeyRecord>> loadSignedPreKeys() async => [
    for (final r in db.select('SELECT record FROM signed_prekeys'))
      SignedPreKeyRecord.fromSerialized(r['record'] as Uint8List),
  ];
  @override
  Future<void> storeSignedPreKey(int id, SignedPreKeyRecord r) async =>
      db.execute('INSERT INTO signed_prekeys VALUES(?,?)', [id, r.serialize()]);
  @override
  Future<bool> containsSignedPreKey(int id) async =>
      _blob('signed_prekeys', 'id', id) != null;
  @override
  Future<void> removeSignedPreKey(int id) async =>
      db.execute('DELETE FROM signed_prekeys WHERE id = ?', [id]);

  @override
  Future<SessionRecord> loadSession(SignalProtocolAddress a) async {
    final b = _blob('sessions', 'addr', a.getName());
    return b == null ? SessionRecord() : SessionRecord.fromSerialized(b);
  }

  @override
  Future<List<int>> getSubDeviceSessions(String name) async => [];
  @override
  Future<void> storeSession(SignalProtocolAddress a, SessionRecord r) async =>
      db.execute('INSERT OR REPLACE INTO sessions VALUES(?,?)', [
        a.getName(),
        r.serialize(),
      ]);
  @override
  Future<bool> containsSession(SignalProtocolAddress a) async =>
      _blob('sessions', 'addr', a.getName()) != null;
  @override
  Future<void> deleteSession(SignalProtocolAddress a) async =>
      deleteAllSessions(a.getName());
  @override
  Future<void> deleteAllSessions(String name) async =>
      db.execute('DELETE FROM sessions WHERE addr = ?', [name]);
}
