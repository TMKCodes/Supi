import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// What a phone needs to have a relay pass on the sound and picture of a call
/// when no direct path exists.
class Forward {
  const Forward(this.host, this.port, this.user, this.password);

  final String host;
  final int port;
  final String user;
  final String password;

  Map<String, dynamic> toJson() => {
    'host': host,
    'port': port,
    'user': user,
    'pass': password,
  };

  /// Throws when it is not plausible. It may come from a contact.
  factory Forward.fromJson(Map<String, dynamic> j) {
    final f = Forward(
      j['host'] as String,
      j['port'] as int,
      j['user'] as String,
      j['pass'] as String,
    );
    final word = RegExp(r'^[A-Za-z0-9+/=:]{1,100}$');
    if (!RegExp(r'^[A-Za-z0-9.-]{1,253}$').hasMatch(f.host) ||
        f.port < 1 ||
        f.port > 65535 ||
        !word.hasMatch(f.user) ||
        !word.hasMatch(f.password)) {
      throw const FormatException('bad forward');
    }
    return f;
  }
}

/// Passes on the encrypted packets of calls that find no direct path. Speaks as
/// much of TURN (RFC 8656, over UDP) as WebRTC needs.
///
/// Unlike an ordinary TURN server it only connects two phones that both signed
/// in here, so it cannot be used to reach anything else. The addresses it gives
/// out are made up for that reason and exist only in here.
class Forwarder {
  Forwarder._(this._socket) {
    _socket.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (Datagram? d; (d = _socket.receive()) != null;) {
        try {
          _onPacket(d!);
        } catch (_) {
          // Not something a phone would send.
        }
      }
    }, onError: (Object _) {});
    _sweeper = Timer.periodic(const Duration(seconds: 30), (_) => _sweep());
  }

  static Future<Forwarder> start({
    Object address = '127.0.0.1',
    int port = 0,
  }) async => Forwarder._(await RawDatagramSocket.bind(address, port));

  static const _cookie = 0x2112A442;
  static const _realm = 'supi';
  static const _maxPlaces = 2000;

  /// Two phones, each with a few networks, that may look for new paths.
  static const _maxPerUser = 24;

  /// Bytes a second for each place: several times what a video call takes.
  static const _rate = 625000;

  final RawDatagramSocket _socket;
  late final Timer _sweeper;
  final _random = Random.secure();
  late final _secret = _bytes(32);

  /// By the phone's own address, and by the address it was given here.
  final _places = <String, _Place>{};
  final _given = <String, _Place>{};

  int get port => _socket.port;
  int get places => _places.length;

  /// How many bytes were passed on.
  int passedOn = 0;

  /// Replaced in tests to look at what goes through here.
  void Function(Uint8List payload)? onPassed;

  Uint8List _bytes(int n) =>
      Uint8List.fromList([for (var i = 0; i < n; i++) _random.nextInt(256)]);

  int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// A name and password for one call. Whoever holds them can use this for a day.
  (String user, String password) newUser() {
    final id = base64.encode(_bytes(12));
    final user = '${_now + const Duration(days: 1).inSeconds}:$id';
    return (user, _password(user));
  }

  String _password(String user) =>
      base64.encode(Hmac(sha256, _secret).convert(utf8.encode(user)).bytes);

  // --- packets -------------------------------------------------------------

  void _onPacket(Datagram d) {
    final b = d.data;
    if (b.length < 4) return;
    final v = ByteData.sublistView(b);
    final from = '${d.address.address} ${d.port}';
    if (b[0] >> 6 == 1) {
      final length = v.getUint16(2);
      if (length > b.length - 4) return;
      final p = _places[from];
      final to = p?.channels[v.getUint16(0)];
      if (to != null) _pass(p!, to, Uint8List.sublistView(b, 4, 4 + length));
      return;
    }
    if (b[0] >> 6 != 0 || b.length < 20 || v.getUint32(4) != _cookie) return;
    if (v.getUint16(2) != b.length - 20) return;
    final m = TurnMessage.parse(b);
    if (m.type == _sendIndication) {
      final p = _places[from];
      final data = m.all[_data]?.firstOrNull;
      final to = m.all[_peer]?.firstOrNull;
      if (p != null && data != null && to != null) {
        _pass(p, TurnAddress.read(to), data);
      }
      return;
    }
    if (m.type == _binding) {
      return _reply(d, m, [(_mapped, TurnAddress.of(d).write())]);
    }
    if (!const {_allocate, _refresh, _permit, _bindChannel}.contains(m.type)) {
      return;
    }
    final key = _check(d, m);
    if (key != null) _answer(d, m, from, key);
  }

  /// Whether the sender knows the password. Returns the key for the reply.
  Uint8List? _check(Datagram d, TurnMessage m) {
    final user = m.text(_user), nonce = m.text(_nonce);
    if (m.signedLength == null || user == null || nonce == null) {
      return _refuse(d, m, 401, 'Unauthorized', nonce: _newNonce(d, _now));
    }
    final made = int.tryParse(nonce.split('-').first, radix: 16) ?? 0;
    if (nonce != _newNonce(d, made) || _now - made > 3600) {
      return _refuse(d, m, 438, 'Stale Nonce', nonce: _newNonce(d, _now));
    }
    final key = Uint8List.fromList(
      md5.convert(utf8.encode('$user:$_realm:${_password(user)}')).bytes,
    );
    final want = Hmac(sha1, key).convert(m.signed!).bytes;
    final got = m.all[_integrity]!.first;
    var wrong = got.length ^ want.length;
    for (var i = 0; i < min(got.length, want.length); i++) {
      wrong |= got[i] ^ want[i];
    }
    final ends = int.tryParse(user.split(':').first) ?? 0;
    if (wrong != 0 || (m.type == _allocate && ends < _now)) {
      return _refuse(d, m, 401, 'Unauthorized', nonce: _newNonce(d, _now));
    }
    return key;
  }

  /// Bound to the address, so that nobody can sign in for someone else.
  String _newNonce(Datagram d, int at) {
    final time = at.toRadixString(16);
    final mac = Hmac(
      sha256,
      _secret,
    ).convert(utf8.encode('nonce $time ${d.address.address} ${d.port}'));
    return '$time-${'$mac'.substring(0, 24)}';
  }

  void _answer(Datagram d, TurnMessage m, String from, Uint8List key) {
    final user = m.text(_user)!;
    var p = _places[from];
    if (p != null && p.ends < _now) {
      _remove(p);
      p = null;
    }
    if (m.type == _allocate) {
      if (p != null) {
        // The same request again, because the first reply got lost.
        if (p.request != m.id) {
          _refuse(d, m, 437, 'Allocation Mismatch', key: key);
          return;
        }
      } else {
        if (m.all[_transport]?.first.first != 17) {
          _refuse(d, m, 442, 'Unsupported Transport Protocol', key: key);
          return;
        }
        if (m.all[_family]?.first.first == 2) {
          _refuse(d, m, 440, 'Address Family not Supported', key: key);
          return;
        }
        if (_places.length >= _maxPlaces ||
            _places.values.where((p) => p.user == user).length >= _maxPerUser) {
          _refuse(d, m, 486, 'Allocation Quota Reached', key: key);
          return;
        }
        p = _Place(d.address, d.port, from, user, m.id, _newAddress());
        _places[from] = p;
        _given['${p.given}'] = p;
      }
      final life = _life(m);
      p.ends = _now + life;
      return _reply(d, m, [
        (_relayed, p.given.write()),
        (_lifetime, _uint32(life)),
        (_mapped, TurnAddress.of(d).write()),
      ], key: key);
    }
    if (p == null || p.user != user) {
      _refuse(d, m, 437, 'Allocation Mismatch', key: key);
      return;
    }
    switch (m.type) {
      case _refresh:
        final life = _life(m);
        life == 0 ? _remove(p) : p.ends = _now + life;
        _reply(d, m, [(_lifetime, _uint32(life))], key: key);
      case _permit:
        final peers = m.all[_peer] ?? const [];
        if (peers.isEmpty || peers.length + p.allowed.length > 200) {
          _refuse(d, m, 400, 'Bad Request', key: key);
          return;
        }
        for (final a in peers) {
          p.allowed[TurnAddress.read(a).host] = _now + 300;
        }
        _reply(d, m, const [], key: key);
      case _bindChannel:
        final n = ByteData.sublistView(m.all[_channel]!.first).getUint16(0);
        final a = TurnAddress.read(m.all[_peer]!.first);
        final had = p.channels[n], same = p.channelOf['$a'];
        if (n < 0x4000 ||
            n > 0x4FFF ||
            (had != null && '$had' != '$a') ||
            (same != null && same != n) ||
            p.channels.length >= 200) {
          _refuse(d, m, 400, 'Bad Request', key: key);
          return;
        }
        p.channels[n] = a;
        p.channelOf['$a'] = n;
        p.allowed[a.host] = _now + 600;
        _reply(d, m, const [], key: key);
    }
  }

  int _life(TurnMessage m) {
    final asked = m.all[_lifetime]?.firstOrNull;
    if (asked == null) return 600;
    final s = ByteData.sublistView(asked).getUint32(0);
    return s == 0 && m.type == _refresh ? 0 : s.clamp(600, 3600);
  }

  /// From a range that the internet does not use.
  TurnAddress _newAddress() {
    while (true) {
      final a = TurnAddress(
        Uint8List.fromList([
          198,
          18 + _random.nextInt(2),
          _random.nextInt(256),
          1 + _random.nextInt(254),
        ]),
        1024 + _random.nextInt(64512),
      );
      if (!_given.containsKey('$a')) return a;
    }
  }

  void _pass(_Place from, TurnAddress to, Uint8List data) {
    final p = _given['$to'];
    // Both sides must have agreed to talk to each other.
    if (p == null ||
        min(from.ends, p.ends) < _now ||
        (from.allowed[to.host] ?? 0) < _now ||
        (p.allowed[from.given.host] ?? 0) < _now ||
        !from.spend(data.length)) {
      return;
    }
    passedOn += data.length;
    onPassed?.call(data);
    final n = p.channelOf['${from.given}'];
    final Uint8List out;
    if (n != null) {
      out = Uint8List(4 + data.length)..setAll(4, data);
      ByteData.sublistView(out)
        ..setUint16(0, n)
        ..setUint16(2, data.length);
    } else {
      out = TurnMessage.write(_dataIndication, _bytes(12), [
        (_peer, from.given.write()),
        (_data, data),
      ]);
    }
    _socket.send(out, p.address, p.port);
  }

  void _reply(
    Datagram d,
    TurnMessage m,
    List<(int, List<int>)> attributes, {
    Uint8List? key,
    bool ok = true,
  }) {
    _socket.send(
      TurnMessage.write(
        m.type | (ok ? 0x100 : 0x110),
        m.idBytes,
        attributes,
        key,
      ),
      d.address,
      d.port,
    );
  }

  Null _refuse(
    Datagram d,
    TurnMessage m,
    int code,
    String why, {
    String? nonce,
    Uint8List? key,
  }) {
    _reply(
      d,
      m,
      [
        (_error, [0, 0, code ~/ 100, code % 100, ...utf8.encode(why)]),
        if (nonce != null) ...[
          (_realmName, utf8.encode(_realm)),
          (_nonce, utf8.encode(nonce)),
        ],
      ],
      key: key,
      ok: false,
    );
    return null;
  }

  void _remove(_Place p) {
    _places.remove(p.key);
    _given.remove('${p.given}');
  }

  void _sweep() {
    for (final p in _places.values.toList()) {
      if (p.ends < _now) _remove(p);
      p.allowed.removeWhere((_, ends) => ends < _now);
    }
  }

  void stop() {
    _sweeper.cancel();
    _socket.close();
  }
}

/// What one phone, on one of its networks, holds here.
class _Place {
  _Place(
    this.address,
    this.port,
    this.key,
    this.user,
    this.request,
    this.given,
  );

  final InternetAddress address;
  final int port;
  final String key;
  final String user;
  final String request;
  final TurnAddress given;
  int ends = 0;
  final allowed = <String, int>{};
  final channels = <int, TurnAddress>{};
  final channelOf = <String, int>{};

  double _left = Forwarder._rate.toDouble();
  final _clock = Stopwatch()..start();

  bool spend(int bytes) {
    _left = min(
      Forwarder._rate.toDouble(),
      _left + _clock.elapsedMicroseconds * Forwarder._rate / 1e6,
    );
    _clock.reset();
    if (_left < bytes) return false;
    _left -= bytes;
    return true;
  }
}

class TurnAddress {
  TurnAddress(this.ip, this.port);

  factory TurnAddress.of(Datagram d) =>
      TurnAddress(d.address.rawAddress, d.port);

  factory TurnAddress.read(Uint8List b) {
    if (b.length != 8 || b[1] != 1) throw const FormatException('address');
    return TurnAddress(
      Uint8List.fromList([for (var i = 0; i < 4; i++) b[4 + i] ^ _mask[i]]),
      ByteData.sublistView(b).getUint16(2) ^ 0x2112,
    );
  }

  static const _mask = [0x21, 0x12, 0xA4, 0x42];

  final Uint8List ip;
  final int port;

  String get host => ip.join('.');

  Uint8List write() {
    final out = Uint8List(8)..[1] = 1;
    ByteData.sublistView(out).setUint16(2, port ^ 0x2112);
    for (var i = 0; i < 4; i++) {
      out[4 + i] = ip[i] ^ _mask[i];
    }
    return out;
  }

  @override
  String toString() => '$host:$port';
}

const _binding = 0x001, _allocate = 0x003, _refresh = 0x004;
const _permit = 0x008, _bindChannel = 0x009;
const _sendIndication = 0x016, _dataIndication = 0x017;

const _user = 0x06, _integrity = 0x08, _error = 0x09, _channel = 0x0C;
const _lifetime = 0x0D, _peer = 0x12, _data = 0x13, _realmName = 0x14;
const _nonce = 0x15, _relayed = 0x16, _family = 0x17, _transport = 0x19;
const _mapped = 0x20;

Uint8List _uint32(int n) => Uint8List(4)..buffer.asByteData().setUint32(0, n);

/// One request, reply or packet of the protocol.
class TurnMessage {
  TurnMessage._(this.bytes, this.type, this.all, this.signedLength);

  /// Throws when it is cut short.
  factory TurnMessage.parse(Uint8List b) {
    final v = ByteData.sublistView(b);
    final all = <int, List<Uint8List>>{};
    int? signed;
    for (var at = 20; at < b.length;) {
      final kind = v.getUint16(at), length = v.getUint16(at + 2);
      final value = Uint8List.sublistView(b, at + 4, at + 4 + length);
      // Nothing after the signature counts.
      if (signed == null) all.putIfAbsent(kind, () => []).add(value);
      if (kind == _integrity) signed ??= at;
      at += 4 + (length + 3) ~/ 4 * 4;
    }
    return TurnMessage._(b, v.getUint16(0), all, signed);
  }

  final Uint8List bytes;
  final int type;
  final Map<int, List<Uint8List>> all;
  final int? signedLength;

  Uint8List get idBytes => Uint8List.sublistView(bytes, 8, 20);
  String get id => idBytes.join(' ');

  String? text(int kind) {
    final v = all[kind]?.firstOrNull;
    return v == null ? null : utf8.decode(v);
  }

  /// What the signature covers. Its length field counts the signature too.
  Uint8List? get signed {
    final n = signedLength;
    if (n == null) return null;
    final out = Uint8List.fromList(Uint8List.sublistView(bytes, 0, n));
    ByteData.sublistView(out).setUint16(2, n - 20 + 24);
    return out;
  }

  static Uint8List write(
    int type,
    List<int> id,
    List<(int, List<int>)> attributes, [
    Uint8List? key,
  ]) {
    final body = BytesBuilder();
    for (final (kind, value) in attributes) {
      body
        ..add([kind >> 8, kind & 255, value.length >> 8, value.length & 255])
        ..add(value)
        ..add(Uint8List(-value.length % 4));
    }
    final content = body.takeBytes();
    final length = content.length + (key == null ? 0 : 24);
    final head = Uint8List(20)..setAll(8, id);
    ByteData.sublistView(head)
      ..setUint16(0, type)
      ..setUint16(2, length)
      ..setUint32(4, Forwarder._cookie);
    final out = [...head, ...content];
    if (key != null) {
      out.addAll([0, _integrity, 0, 20, ...Hmac(sha1, key).convert(out).bytes]);
    }
    return Uint8List.fromList(out);
  }
}
