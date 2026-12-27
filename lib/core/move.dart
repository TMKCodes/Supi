import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'engine.dart';
import 'forwarder.dart';
import 'nostr.dart';
import 'quantum.dart';
import 'relay_pool.dart';
import 'safe.dart';
import 'store.dart';

/// What takes an account to another device: the encrypted database, and what
/// opens it.
class Cargo {
  Cargo(this.file, this.key, {this.passphrase, this.safeKey});

  final File file;
  final Uint8List key;

  /// Only with a passphrase. The new device seals the key again with its own
  /// chip, which it can do only when it knows both.
  final String? passphrase;
  final Uint8List? safeKey;

  /// Opens the database once and makes it fit this device. Throws when it is not
  /// a whole account.
  Future<void> settle({Newcomer? newcomer}) async {
    final db = openEncrypted(file.path, key);
    try {
      newcomer?.moveIn(db);
      final ok = db.select('PRAGMA quick_check').first.values.first == 'ok';
      if (!ok || db.get('identity') == null || db.get('moved') != null) {
        throw const FormatException('not an account');
      }
      final p = passphrase, k = safeKey;
      if ((db.get('safe.box') != null) != (p != null && k != null)) {
        throw const FormatException('passphrase missing');
      }
      if (p != null) await Safe.adopt(db, k!, p);
      db.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      db.close();
    }
  }
}

/// The app on the device that is left.
abstract class Leaving {
  /// Stops the messenger, so that nothing changes any more.
  Future<Cargo> pack();

  /// Goes on as before, unless [retire] was called. Then it asks the user.
  Future<void> resume();

  /// From here on this device never uses the account by itself again.
  Future<void> retire();
  Future<void> erase();
}

/// The app on the main device, when another one joins its account and nothing
/// goes away.
abstract class Lending {
  String get account;

  /// Puts the other device on the list and copies the account for it.
  Future<Cargo> pack(Json application);

  /// It runs there.
  Future<void> confirm();

  /// It does not, so the other device goes off the list again.
  Future<void> takeBack();
}

/// The app on the new device.
abstract class Arriving {
  /// What the user's other devices call this one.
  String get name;

  /// Where the database goes until everything is certain.
  Future<File> stage();
  Future<void> install(Cargo c);
}

enum MoveStage {
  /// Shows a code, or waits for one.
  code,
  linking,

  /// Both devices show a number, and the user says whether it is the same.
  compare,
  sending,
  finishing,
  done,
  failed,

  /// The connection ended at the one moment where a device cannot know whether
  /// the other one took over. Only the user can tell.
  unsure,
}

class _Stop implements Exception {
  const _Stop(this.text);
  final String text;
}

/// Moves an account from one device to another. It exists on one device at a
/// time, because two that use the same keys would break the encryption of both.
///
/// One device shows a code with a secret, the other one reads it. They find each
/// other over relays and then connect directly. The order at the end makes sure
/// that the account is never lost and never used twice:
///
///   new: got    has everything, checked it, uses nothing yet
///   old: go     has written down that it gave the account away
///   new: done   uses it, so that the old one can erase it
///
/// The same way links another device to the account. That one gets a copy without
/// any of the old one's keys, and both go on.
class Mover {
  Mover.leaving(Leaving this._old, this.relays, this._openWire)
    : _new = null,
      _wants = null,
      _lend = null {
    _begin();
  }

  Mover.linking(Lending this._lend, this.relays, this._openWire)
    : _new = null,
      _wants = null,
      _old = null {
    _begin();
  }

  /// [link] is what the user chose here. The other device has to agree, so that
  /// nobody erases an account that they only wanted to share.
  Mover.arriving(Arriving this._new, this.relays, this._openWire, {bool? link})
    : _old = null,
      _lend = null,
      _wants = link {
    _begin();
  }

  static const prefix = 'supi-move:';
  static const _piece = 24 * 1024;

  /// Tests are less patient.
  static Duration linkLimit = const Duration(seconds: 40);
  static Duration lastLimit = const Duration(minutes: 2);

  final Leaving? _old;
  final Lending? _lend;
  final Arriving? _new;
  final bool? _wants;
  final List<String> relays;
  final Future<Wire> Function(Forward? forward) _openWire;

  /// Whether this device has the account already.
  bool get leaves => _new == null;

  /// Whether both devices keep the account.
  bool get links => _lend != null || (_wants ?? _newcomer != null);
  Newcomer? _newcomer;

  MoveStage stage = MoveStage.code;

  /// On the old device, while the messenger still runs there.
  bool get canStillLeave =>
      leaves &&
      (stage == MoveStage.code ||
          stage == MoveStage.linking ||
          stage == MoveStage.compare);

  /// From 0 to 1 while [MoveStage.sending].
  double progress = 0;

  /// Why it failed, in words for the user.
  String? problem;

  /// The same on both devices, unless somebody else is in between.
  String? digits;
  void Function()? onChange;

  final _box = NostrKey.generate();
  final _secret = randomBytes(32);
  late final RelayPool _pool;

  /// What the other device can reach.
  late List<String> _via = relays.take(3).toList();
  String? _peer;
  Uint8List? _key;
  Wire? _wire;
  bool _over = false;
  Future<Cargo>? _packing;

  /// The old device is about to give the account away, or has done so.
  bool _given = false;
  final _lost = Completer<void>();
  final _heard = <String, Completer<Json>>{};
  final _confirmed = Completer<bool>();
  Timer? _limit;

  // The database as it arrives.
  File? _file;
  RandomAccessFile? _out;
  int _size = 0, _at = 0;
  Digest? _digest;
  late final _hash = sha256.startChunkedConversion(
    ChunkedConversionSink.withCallback((d) => _digest = d.single),
  );

  /// Shown to the other device. Whoever sees it can only pretend to be that
  /// device, and then the numbers differ.
  late final String code = () {
    final b = BytesBuilder()
      ..addByte(1)
      ..addByte(leaves ? 1 : 0)
      ..add(fromHex(_box.pub))
      ..add(_secret);
    for (final r in _via) {
      final e = utf8.encode(r);
      b
        ..addByte(e.length)
        ..add(e);
    }
    return prefix + base64Url.encode(b.toBytes()).replaceAll('=', '');
  }();

  void _begin() {
    _pool = RelayPool(
      onEvents: _onEvents,
      sinceFor: (_) =>
          DateTime.now().millisecondsSinceEpoch ~/ 1000 -
          timestampJitter.inSeconds -
          3600,
      onSynced: (_, _) {},
      onStatus: () => onChange?.call(),
    );
    _pool.listen(_via, [_box]);
  }

  /// Whether the other device can find this one yet.
  bool get online => _via.any(_pool.isConnected);

  void _to(MoveStage s) {
    if (_over) return;
    stage = s;
    onChange?.call();
  }

  // --- finding each other --------------------------------------------------

  /// Takes the code that the other device shows. Throws a [FormatException] with
  /// words for the user when it is not one.
  void use(String text) {
    if (_over || stage != MoveStage.code) return;
    final m = RegExp(r'supi-move:([A-Za-z0-9_-]+)').firstMatch(text);
    if (m == null) {
      throw const FormatException(
        'That is not a code for moving. The other device shows one.',
      );
    }
    final String pub;
    final Uint8List secret;
    final via = <String>[];
    final bool theirsLeaves;
    try {
      final b = base64Url.decode(base64Url.normalize(m[1]!));
      if (b[0] != 1) throw const FormatException();
      theirsLeaves = b[1] == 1;
      pub = toHex(b.sublist(2, 34));
      secret = Uint8List.fromList(b.sublist(34, 66));
      for (var at = 66; at < b.length;) {
        final end = at + 1 + b[at];
        via.add(normalizeRelay(utf8.decode(b.sublist(at + 1, end)))!);
        at = end;
      }
      if (via.isEmpty || via.length > 3) throw const FormatException();
    } catch (_) {
      throw const FormatException('This code is incomplete. Copy all of it.');
    }
    if (pub == _box.pub) {
      throw const FormatException('This is the code of this device.');
    }
    if (theirsLeaves == leaves) {
      throw FormatException(
        leaves
            ? 'The other device has an account already. Open Supi on a device '
                  'where you have not started yet.'
            : 'The other device has no account to move.',
      );
    }
    _via = via;
    _pool.listen(_via, [_box]);
    _peer = pub;
    _key = _agree(secret, shower: pub, reader: _box.pub);
    _link(() async {
      final forward = await _pool.forward(_via);
      final sdp = await (await _connect(forward)).offer();
      await _mail({
        'from': _box.pub,
        'x': _seal('offer', {'sdp': sdp, 'forward': ?forward?.toJson()}),
      });
    });
  }

  /// A key that takes both the secret of the code and a private key of either
  /// device. The secret also holds against quantum computers.
  Uint8List _agree(
    Uint8List secret, {
    required String shower,
    required String reader,
  }) {
    final shared = Nip44.conversationKey(_box.priv, _peer!);
    final key = Uint8List.fromList(
      Hmac(sha256, secret).convert([
        ...utf8.encode('supi move 1'),
        ...shared,
        ...fromHex(shower),
        ...fromHex(reader),
      ]).bytes,
    );
    final d = Hmac(sha256, key).convert(utf8.encode('number')).bytes;
    final n = ByteData.sublistView(Uint8List.fromList(d)).getUint32(0);
    final text = '${n % 1000000}'.padLeft(6, '0');
    digits = '${text.substring(0, 3)} ${text.substring(3)}';
    return key;
  }

  void _link(Future<void> Function() work) {
    _to(MoveStage.linking);
    _limit = Timer(
      linkLimit,
      () => _fail(
        const _Stop(
          'The devices could not reach each other. Connect both to the same '
          'Wi-Fi and try again.',
        ),
      ),
    );
    unawaited(work().catchError(_fail));
  }

  Future<Wire> _connect(Forward? forward) async {
    final w = await _openWire(forward);
    if (_over) {
      unawaited(w.close());
      throw const _Stop('');
    }
    _wire = w;
    w.onText = _onText;
    var open = false;
    w.onOpen = (yes) {
      if (yes && !open) {
        open = true;
        _limit?.cancel();
        unawaited(_run().catchError(_fail));
      } else if (!yes && open && !_lost.isCompleted) {
        _lost.complete();
      }
    };
    return w;
  }

  String _seal(String what, Json j) =>
      base64.encode(Quantum.seal(_key!, '$leaves $what', _utf8(j)));

  /// Throws unless the other device sealed it, as a [what].
  static Json _open(Uint8List key, bool theirs, String what, Object? x) =>
      jsonDecode(
        utf8.decode(
          Quantum.open(key, '$theirs $what', base64.decode(x! as String)),
        ),
      ) as Json;

  static List<int> _utf8(Json j) => utf8.encode(jsonEncode(j));

  /// Over the relays, sealed for the other device.
  Future<void> _mail(Json j) async {
    for (var i = 0; i < 20 && !_over; i++) {
      if (await _pool.publish(_via, wrap(jsonEncode(j), _peer!))) return;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  Future<void> _onEvents(String _, List<NostrEvent> events) async {
    for (final e in events) {
      if (_over) return;
      try {
        final j = jsonDecode(unwrap(e, _box.priv)) as Json;
        if (j['say'] case final String what) {
          _take(what, _open(_key!, !leaves, 'say $what', j['x']));
        } else if (j['from'] case final String from when _peer == null) {
          _peer = from;
          final Json offer;
          final Uint8List key;
          try {
            key = _agree(_secret, shower: _box.pub, reader: from);
            offer = _open(key, !leaves, 'offer', j['x']);
          } catch (_) {
            // Somebody who does not know the code.
            _peer = digits = null;
            rethrow;
          }
          _key = key;
          final forward = offer['forward'] == null
              ? null
              : Forward.fromJson(offer['forward'] as Json);
          _link(() async {
            final w = await _connect(forward);
            final sdp = await w.answer(offer['sdp'] as String);
            await _mail({
              'x': _seal('answer', {'sdp': sdp}),
            });
          });
        } else if (j['from'] == null && _wire != null) {
          final answer = _open(_key!, !leaves, 'answer', j['x']);
          await _wire!.accept(answer['sdp'] as String);
        }
      } catch (_) {
        // Relays and strangers can put anything here.
      }
    }
  }

  // --- once connected ------------------------------------------------------

  /// With [surely], over the relays too, in case the connection just ended.
  Future<void> _say(String what, Json j, {bool surely = false}) async {
    final x = _seal('say $what', j);
    if (surely) unawaited(_mail({'say': what, 'x': x}));
    try {
      await _wire!.send(jsonEncode(['S', what, x]));
    } catch (_) {
      if (!surely) throw const _Stop(_cut);
    }
  }

  static const _cut =
      'The connection ended too early. Nothing was changed. Keep both devices '
      'on with Supi open, and try again.';

  void _take(String what, Json j) {
    if (what == 'no') {
      return _fail(const _Stop('It was cancelled on the other device.'));
    }
    final c = _heard.putIfAbsent(what, Completer.new);
    if (c.isCompleted) return;
    if (what == 'start' && _file != null) {
      // At once, because the first piece comes right behind.
      _size = j['size'] as int;
      if (_size <= 0) throw const FormatException('empty');
      _out = _file!.openSync(mode: FileMode.write);
    }
    c.complete(j);
  }

  /// Waits until the other device says [what]. Unless [surely], the end of the
  /// connection ends the wait too.
  Future<Json> _hear(String what, {bool surely = false}) {
    final said = _heard.putIfAbsent(what, Completer.new).future;
    return surely
        ? said
        : Future.any([said, _lost.future.then((_) => throw const _Stop(_cut))]);
  }

  void _onText(String text) {
    if (_over) return;
    try {
      final m = jsonDecode(text) as List;
      switch (m[0]) {
        case 'S':
          final what = m[1] as String;
          _take(what, _open(_key!, !leaves, 'say $what', m[2]));
        case 'D' when _out != null:
          final b = base64.decode(m[1] as String);
          if (_at + b.length > _size) throw const FormatException('too much');
          _out!.writeFromSync(b);
          _hash.add(b);
          _at += b.length;
          _share(_at / _size);
      }
    } on FileSystemException {
      _fail(const _Stop('There is not enough free space on this device.'));
    } catch (_) {
      _fail(const _Stop('What arrived was damaged. Nothing was changed.'));
    }
  }

  void _share(double p) {
    final before = progress;
    progress = p;
    if ((p * 200).floor() != (before * 200).floor()) {
      onChange?.call();
    }
  }

  Future<void> _run() async {
    _file = await _new?.stage();
    if (_over) return;
    await _say('hi', {
      'leaves': leaves,
      'schema': schemaVersion,
      'link': ?_lend?.account,
      'want': ?_wants,
    });
    final hi = await _hear('hi');
    if (hi['leaves'] == leaves) throw const _Stop(_cut);
    if (leaves && (hi['schema'] as int) < schemaVersion) {
      throw const _Stop('Update Supi on the new device first.');
    }
    final theirs = leaves ? hi['want'] as bool? : hi['link'] != null;
    final mine = leaves ? _lend != null : _wants;
    if (theirs != null && mine != null && theirs != mine) {
      throw _Stop(
        mine
            ? 'You chose to link here, but to move on the other device. Nothing '
                  'was changed. Choose the same on both.'
            : 'You chose to move here, but to link on the other device. Nothing '
                  'was changed. Choose the same on both.',
      );
    }
    if (_new != null && hi['link'] != null) {
      final n = _newcomer = Newcomer.make();
      await _say('join', n.application(hi['link'] as String, _new.name));
    }
    _to(MoveStage.compare);
    if (_lend != null) return _lendOut();
    leaves ? await _leave() : await _arrive();
  }

  /// On the device that is left: whether both show the same number.
  void confirm(bool same) {
    if (stage == MoveStage.compare && !_confirmed.isCompleted) {
      _confirmed.complete(same);
    }
  }

  /// False when it ended meanwhile.
  Future<bool> _agreed() async {
    final same = await Future.any([
      _confirmed.future,
      _lost.future.then((_) => throw const _Stop(_cut)),
    ]);
    if (!same) {
      await _say('no', {});
      throw const _Stop(
        'The numbers were different, so nothing was moved. Start again with a '
        'new code, and let nobody else see it.',
      );
    }
    if (_over) return false;
    _to(MoveStage.sending);
    return true;
  }

  Future<void> _lendOut() async {
    if (!await _agreed()) return;
    final application = await _hear('join');
    final c = _lent = await (_packing = _lend!.pack(application));
    if (!await _hand(c)) return;
    await _hear('done', surely: true).timeout(lastLimit * 3);
    if (_over) return;
    _given = true;
    await _lend.confirm();
    _finish();
  }

  Cargo? _lent;

  Future<void> _leave() async {
    if (!await _agreed()) return;
    if (!await _hand(await (_packing = _old!.pack()))) return;
    // The new device tests the database and may stretch a passphrase meanwhile.
    await _hear('got', surely: true).timeout(lastLimit * 3);
    if (_over) return;
    // Written down before the other device may begin.
    _given = true;
    try {
      await _old.retire();
    } catch (_) {
      _given = false;
      rethrow;
    }
    await _say('go', {}, surely: true);
    await _wait('done');
    if (_over) return;
    await _old.erase();
    _finish();
  }

  /// Sends the database. False when it ended meanwhile.
  Future<bool> _hand(Cargo c) async {
    final size = await c.file.length();
    await _say('start', {
      'size': size,
      'key': base64.encode(c.key),
      'pass': ?c.passphrase,
      if (c.safeKey != null) 'safe': base64.encode(c.safeKey!),
    });
    Digest? digest;
    final hash = sha256.startChunkedConversion(
      ChunkedConversionSink.withCallback((d) => digest = d.single),
    );
    final f = await c.file.open();
    try {
      for (var at = 0; at < size;) {
        final b = await f.read(min(_piece, size - at));
        if (_over) return false;
        if (b.isEmpty || _lost.isCompleted) throw const _Stop(_cut);
        hash.add(b);
        try {
          await _wire!.send(jsonEncode(['D', base64.encode(b)]));
        } catch (_) {
          throw const _Stop(_cut);
        }
        at += b.length;
        _share(at / size);
      }
    } finally {
      await f.close();
    }
    hash.close();
    await _say('end', {'sha': '$digest'});
    _to(MoveStage.finishing);
    return true;
  }

  Future<void> _arrive() async {
    final start = await _hear('start');
    _to(MoveStage.sending);
    final end = await _hear('end');
    _out!.closeSync();
    _out = null;
    _hash.close();
    if (_at != _size || '$_digest' != end['sha']) {
      throw const _Stop('What arrived was damaged. Nothing was changed.');
    }
    _to(MoveStage.finishing);
    final cargo = _cargo = Cargo(
      _file!,
      base64.decode(start['key'] as String),
      passphrase: start['pass'] as String?,
      safeKey: start['safe'] == null
          ? null
          : base64.decode(start['safe'] as String),
    );
    try {
      await cargo.settle(newcomer: _newcomer);
    } catch (_) {
      throw const _Stop(
        'What arrived could not be opened. Nothing was changed.',
      );
    }
    if (_over) return;
    // The old device keeps the account, so there is nothing to wait for.
    if (links) return _install();
    _ready = true;
    await _say('got', {}, surely: true);
    await _wait('go');
    if (_over) return;
    await _install();
  }

  /// Asks the user after a while, but still listens.
  Future<void> _wait(String what) async {
    final said = _hear(what, surely: true);
    final patience = Timer(lastLimit, () {
      if (!_installing) _to(MoveStage.unsure);
    });
    try {
      await said;
    } finally {
      patience.cancel();
    }
  }

  Cargo? _cargo;

  /// Everything is here. From now on it is only thrown away on purpose.
  bool _ready = false;
  bool _installing = false;

  Future<void> _install() async {
    if (_installing) return;
    _installing = true;
    await _new!.install(_cargo!);
    await _say('done', {}, surely: true);
    // The other device waits for this, so give the relays a moment.
    if (_lost.isCompleted) {
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    _finish();
  }

  /// On the new device, when unsure: the user saw that the old one gave the
  /// account away.
  Future<void> takeOver() async {
    if (stage != MoveStage.unsure || !_ready) return;
    try {
      await _install();
    } catch (e) {
      _fail(e);
    }
  }

  // --- the end -------------------------------------------------------------

  void _finish() {
    _to(MoveStage.done);
    unawaited(_end());
  }

  void _fail(Object e, [StackTrace? _]) {
    if (_over) return;
    // It gave the account away already, and only the user can take that back.
    if (_given && !links) return _to(MoveStage.unsure);
    // Otherwise the new device might take over what stays here.
    if (_packing != null || _newcomer != null && _wire != null) {
      unawaited(_say('no', {}, surely: true));
    }
    problem = switch (e) {
      _ when _installing && links =>
        'The account could not be stored here. Try again.',
      _ when _installing =>
        'The account could not be stored here. On the other device, choose to '
            'keep using it there.',
      _Stop(:final text) => text,
      TimeoutException() => _cut,
      _ => 'That did not work. Nothing was changed.',
    };
    _to(MoveStage.failed);
    unawaited(_end());
  }

  /// Ends it. Until the new device has everything, this changes nothing.
  Future<void> cancel() async {
    if (_over || _installing) return;
    if (_given && links) return;
    if (_given) {
      // From here on only the user decides. An answer that comes late must not
      // erase what they chose to keep.
      if (stage != MoveStage.unsure) return;
      await _end();
      return _old!.resume();
    }
    if (_key != null && _wire != null) {
      unawaited(_say('no', {}, surely: true));
    }
    await _end();
  }

  Future<void> _end() async {
    if (_over) return;
    _over = true;
    _limit?.cancel();
    _out?.closeSync();
    _out = null;
    final wire = _wire;
    // What was said last still has to get across.
    Timer(const Duration(seconds: 3), () {
      unawaited(wire?.close().catchError((Object _) {}));
      unawaited(_pool.close());
    });
    if (_packing != null && !_given) {
      await _packing!.then((_) {}, onError: (_) {});
      await (_lend?.takeBack() ?? _old!.resume());
    }
    final c = _lent?.file ?? _file;
    if (c != null && c.existsSync()) {
      try {
        c.deleteSync();
      } on FileSystemException {
        // The next move writes over it.
      }
    }
  }
}
