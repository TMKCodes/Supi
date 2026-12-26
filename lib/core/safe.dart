import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart'
    show Curve;
import 'package:pointycastle/export.dart'
    show Argon2BytesGenerator, Argon2Parameters;
import 'package:sqlite3/sqlite3.dart';

import 'nostr.dart';
import 'quantum.dart';
import 'store.dart';

/// Keys that live in the security chip of the phone and cannot be taken out.
/// Whoever wants to try passphrases has to do so on this very phone.
abstract class Chip {
  /// Makes a key. [rounds] is how often this phone can use it in about half a
  /// second.
  Future<({String name, int rounds})> make();

  /// Runs [input] through the key [rounds] times, each on the result of the
  /// last, so that every guess takes that long.
  Future<Uint8List> run(String name, Uint8List input, int rounds);

  /// Destroys all keys but [name].
  Future<void> keepOnly(String? name);
}

/// Seals what people write and send, on top of the encryption of the database.
///
/// Sealing takes only a public key, so messages can be put away while the app
/// is locked. Reading them takes the private key, which is sealed with the
/// passphrase. Without a passphrase it lies in the database.
///
/// Public keys are slow and long, so each one seals only a "pen", a random key
/// that then seals many things.
class Safe {
  Safe(this.db) : _pub = base64.decode(db.get('safe.pub')!) {
    final key = db.get('safe.key');
    if (key != null) _priv = base64.decode(key);
  }

  final Database db;
  Uint8List _pub;
  Uint8List? _priv;

  /// Set once at the start. Without a chip, only the passphrase protects.
  static Chip? chip;

  /// What Argon2id uses, in KB. Tests use less.
  static int memory = 32768;

  /// Waits after wrong guesses. Tests skip it.
  static Future<void> Function(Duration) pause = Future<void>.delayed;

  static const minLength = 8;

  /// More on computers, which have no chip that slows down guessing.
  static int passes = 2;

  /// A pen stays in memory this long while locked, so that not every message
  /// needs one of its own.
  static const penLife = Duration(minutes: 30);

  bool get hasPassphrase => db.get('safe.box') != null;
  bool get locked => _priv == null;

  // --- sealing -------------------------------------------------------------

  Uint8List? _penId;
  Timer? _penTimer;
  final _pens = <String, Uint8List>{};
  final _texts = <String, (Uint8List, String)>{};
  final _blobs = <String, (Uint8List, Uint8List)>{};

  /// [what] says what this is and where it belongs. Opening takes the same, so
  /// nobody can swap two of them.
  Uint8List seal(String what, List<int> plain) => sealWith(pen(), what, plain);

  /// The pen in use, for [sealWith] on another core.
  (Uint8List id, Uint8List key) pen() {
    var id = _penId;
    if (id == null) {
      id = randomBytes(8);
      final pen = randomBytes(32);
      db.execute('INSERT INTO pens VALUES(?,?)', [id, _sealPen(_pub, id, pen)]);
      _pens[toHex(id)] = pen;
      _penId = id;
      if (locked) _penTimer = Timer(penLife, dropPen);
    }
    return (id, _pens[toHex(id)]!);
  }

  static Uint8List sealWith(
    (Uint8List id, Uint8List key) pen,
    String what,
    List<int> plain,
  ) => Uint8List.fromList([...pen.$1, ...Quantum.seal(pen.$2, what, plain)]);

  static Uint8List openWith(Uint8List key, String what, Uint8List sealed) =>
      Quantum.open(key, what, sealed.sublist(8));

  Uint8List sealText(String what, String text) => seal(what, utf8.encode(text));

  /// Null while locked. Throws a [FormatException] if somebody changed it.
  Uint8List? open(String what, Uint8List sealed) {
    final key = penOf(sealed);
    return key == null ? null : openWith(key, what, sealed);
  }

  /// What opens [sealed]. Null while locked.
  Uint8List? penOf(Uint8List sealed) {
    if (sealed.length < 8) throw const FormatException('too short');
    final id = Uint8List.sublistView(sealed, 0, 8);
    var pen = _pens[toHex(id)];
    if (pen == null) {
      final priv = _priv;
      if (priv == null) return null;
      final box = db.select('SELECT box FROM pens WHERE id = ?', [
        id,
      ]).firstOrNull?['box'];
      if (box == null) throw const FormatException('no pen');
      pen = _pens[toHex(id)] = _openPen(priv, id, box as Uint8List);
    }
    return pen;
  }

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Like [open], for text. Remembers it, as the interface asks again and again.
  String? openText(String what, Object? sealed) {
    if (sealed is! Uint8List) return '';
    final known = _texts[what];
    if (known != null && _same(known.$1, sealed)) return known.$2;
    final plain = open(what, sealed);
    if (plain == null) return null;
    final text = utf8.decode(plain);
    if (_texts.length > 3000) _texts.clear();
    _texts[what] = (sealed, text);
    return text;
  }

  /// Like [open], for attachments. The same bytes object comes back while it is
  /// remembered, so that the interface does not decode it again.
  Uint8List? openBlob(String what, Object? sealed) {
    if (sealed is! Uint8List) return null;
    final known = _blobs.remove(what);
    final plain = known != null && _same(known.$1, sealed)
        ? known.$2
        : open(what, sealed);
    if (plain == null) return null;
    _blobs[what] = (sealed, plain);
    while (_blobs.length > 12) {
      _blobs.remove(_blobs.keys.first);
    }
    return plain;
  }

  /// Starts a new pen next time. Also needed when the row of the current one
  /// was rolled back.
  void dropPen() {
    _penTimer?.cancel();
    if (_penId != null) _pens.remove(toHex(_penId!));
    _penId = null;
    if (locked) _forget();
  }

  void _forget() {
    _pens.clear();
    _texts.clear();
    _blobs.clear();
  }

  void lock() {
    if (!hasPassphrase) return;
    _priv?.fillRange(0, _priv!.length, 0);
    _priv = null;
    for (final p in _pens.values) {
      p.fillRange(0, p.length, 0);
    }
    dropPen();
  }

  // --- passphrase ----------------------------------------------------------

  /// A copy of the key to everything, for moving to another device.
  Uint8List takeAlong() => Uint8List.fromList(_priv!);

  /// Seals the key that came from another device for this one.
  static Future<void> adopt(
    Database db,
    Uint8List key,
    String passphrase,
  ) async {
    db.execute("DELETE FROM kv WHERE k IN ('safe.box','safe.tries')");
    db.put('safe.key', base64.encode(key));
    await Safe(db).setPassphrase(passphrase, (body) async {
      db.execute('BEGIN IMMEDIATE');
      try {
        body();
        db.execute('COMMIT');
      } catch (_) {
        if (!db.autocommit) db.execute('ROLLBACK');
        rethrow;
      }
    });
  }

  /// Whether [passphrase] was right. Opens the safe if so.
  Future<bool> unlock(String passphrase) async {
    final priv = await _unbox(passphrase);
    if (priv == null) return false;
    if (locked) {
      dropPen();
      _priv = priv;
    }
    return true;
  }

  Future<Uint8List?> _unbox(String passphrase) async {
    final tries = int.tryParse(db.get('safe.tries') ?? '') ?? 0;
    // Counted before, so that restarting the app does not help.
    db.put('safe.tries', '${tries + 1}');
    if (tries >= 5) {
      await pause(Duration(seconds: min(60, 1 << min(6, tries - 4))));
    }
    final s = jsonDecode(db.get('safe.box')!) as Map<String, dynamic>;
    final box = base64.decode(s.remove('box') as String);
    final key = await _derive(s, passphrase);
    try {
      final priv = Quantum.open(key, jsonEncode(s), box);
      db.put('safe.tries', '0');
      return priv;
    } on FormatException {
      return null;
    }
  }

  /// Makes new keys and seals every pen for them. [write] has to run its
  /// argument as one transaction. Null removes the passphrase.
  Future<void> setPassphrase(
    String? passphrase,
    Future<void> Function(void Function()) write,
  ) async {
    final old = Uint8List.fromList(_priv!);
    final (pub, priv) = generate();
    String? box, chipKey;
    if (passphrase != null) {
      final own = await chip?.make();
      chipKey = own?.name;
      final head = {
        'v': 1,
        'chip': own?.name,
        'rounds': own?.rounds,
        'salt': toHex(randomBytes(16)),
        'memory': memory,
        'passes': passes,
      };
      final key = await _derive(head, passphrase);
      box = jsonEncode({
        ...head,
        'box': base64.encode(Quantum.seal(key, jsonEncode(head), priv)),
      });
    }
    final oldPub = _pub;
    final done = <String, Uint8List>{};
    try {
      // Work can go on meanwhile, so look again for new pens inside.
      while (true) {
        final rows = [
          for (final r in db.select('SELECT id, box FROM pens'))
            if (r['id'] case final Uint8List id
                when !done.containsKey(toHex(id)))
              (id, r['box'] as Uint8List),
        ];
        done.addAll(await _again(rows, old, pub));
        var complete = false;
        await write(() {
          final ids = db.select('SELECT id FROM pens').map((r) => r['id']);
          if (!ids.every((id) => done.containsKey(toHex(id as Uint8List)))) {
            return;
          }
          for (final e in done.entries) {
            db.execute('UPDATE pens SET box = ? WHERE id = ?', [
              e.value,
              fromHex(e.key),
            ]);
          }
          db.put('safe.pub', base64.encode(pub));
          db.execute(
            "DELETE FROM kv WHERE k IN ('safe.key','safe.box','safe.tries')",
          );
          box == null
              ? db.put('safe.key', base64.encode(priv))
              : db.put('safe.box', box);
          // Before anything else gets to seal with the old ones. If it was
          // locked meanwhile, it stays so.
          _pub = pub;
          if (box == null || !locked) _priv = priv;
          // An older copy of the database holds the current pen under the old
          // passphrase, so what comes next needs a new one.
          dropPen();
          complete = true;
        });
        if (complete) break;
      }
    } catch (_) {
      _pub = oldPub;
      if (!locked) _priv = old;
      rethrow;
    }
    // Deleted data is overwritten, but the log could still hold the old key.
    db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    // The old key in the chip goes last. What it sealed is worthless now.
    await chip?.keepOnly(chipKey);
  }

  static Future<Map<String, Uint8List>> _again(
    List<(Uint8List, Uint8List)> rows,
    Uint8List old,
    Uint8List pub,
  ) => Isolate.run(
    () => {
      for (final (id, box) in rows)
        toHex(id): _sealPen(pub, id, _openPen(old, id, box)),
    },
  );

  static Future<Uint8List> _derive(
    Map<String, dynamic> h,
    String passphrase,
  ) async {
    final text = utf8.encode(passphrase);
    final salt = fromHex(h['salt'] as String);
    final memory = h['memory'] as int, passes = h['passes'] as int;
    final slow = await Isolate.run(() => stretch(text, salt, memory, passes));
    final name = h['chip'] as String?;
    final hard = name == null
        ? Uint8List(0)
        : await chip!.run(name, slow, h['rounds'] as int);
    return Quantum.hkdf(
      ikm: Uint8List.fromList([...slow, ...hard]),
      salt: salt,
      info: utf8.encode('supi passphrase 1'),
      length: 32,
    );
  }

  // --- key pairs -----------------------------------------------------------

  // An elliptic curve and ML-KEM together, so that both have to be broken.
  static const _curve = 32, _kem = 1568;

  static (Uint8List pub, Uint8List priv) generate() {
    final a = Curve.generateKeyPair();
    final (pub, priv) = Quantum.generate();
    final open = a.publicKey.serialize();
    return (
      Uint8List.fromList([...open, ...pub]),
      Uint8List.fromList([...a.privateKey.serialize(), ...priv, ...open]),
    );
  }

  static Uint8List _penKey(Uint8List curve, Uint8List shared, List<int> sent) =>
      Quantum.hkdf(
        ikm: Uint8List.fromList([...curve, ...shared]),
        salt: Uint8List(32),
        info: [...utf8.encode('supi pen 1|'), ...sha256.convert(sent).bytes],
        length: 32,
      );

  static Uint8List _sealPen(Uint8List pub, Uint8List id, Uint8List pen) {
    final once = Curve.generateKeyPair();
    final curve = Curve.calculateAgreement(
      Curve.decodePoint(pub.sublist(0, _curve + 1), 0),
      once.privateKey,
    );
    final (ct, shared) = Quantum.encapsulate(pub.sublist(_curve + 1));
    final sent = [...once.publicKey.serialize(), ...ct];
    final to = pub.sublist(0, _curve + 1);
    return Uint8List.fromList([
      ...sent,
      ...Quantum.seal(
        _penKey(curve, shared, [...sent, ...to]),
        'pen ${toHex(id)}',
        pen,
      ),
    ]);
  }

  static Uint8List _openPen(Uint8List priv, Uint8List id, Uint8List box) {
    const head = _curve + 1 + _kem;
    if (box.length < head) throw const FormatException('bad pen');
    final sent = box.sublist(0, head);
    final to = priv.sublist(priv.length - _curve - 1);
    final curve = Curve.calculateAgreement(
      Curve.decodePoint(sent.sublist(0, _curve + 1), 0),
      Curve.decodePrivatePoint(priv.sublist(0, _curve)),
    );
    final shared = Quantum.decapsulate(
      priv.sublist(_curve, priv.length - _curve - 1),
      sent.sublist(_curve + 1),
    );
    return Quantum.open(
      _penKey(curve, shared, [...sent, ...to]),
      'pen ${toHex(id)}',
      box.sublist(head),
    );
  }
}

/// Argon2id, which needs time and memory for every guess.
Uint8List stretch(
  Uint8List text,
  Uint8List salt,
  int memory,
  int passes, {
  int lanes = 1,
  Uint8List? secret,
  Uint8List? extra,
}) =>
    (Argon2BytesGenerator()..init(
          Argon2Parameters(
            Argon2Parameters.ARGON2_id,
            salt,
            desiredKeyLength: 32,
            iterations: passes,
            memory: memory,
            lanes: lanes,
            secret: secret,
            additional: extra,
          ),
        ))
        .process(text);
