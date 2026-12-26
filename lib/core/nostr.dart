/// Outer envelope: Nostr events (NIP-01) with NIP-59 style gift wrapping and
/// NIP-44 v2 encryption. Relays see a random one-time sender key, a mailbox
/// key, and padded ciphertext. Nothing else.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:bip340/bip340.dart' as bip340;
import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart'
    show ChaCha7539Engine, ECCurve_secp256k1, KeyParameter, ParametersWithIV;

const giftWrapKind = 1059;
const authKind = 22242;

final _rng = Random.secure();
final _curve = ECCurve_secp256k1();

Uint8List randomBytes(int n) =>
    Uint8List.fromList(List.generate(n, (_) => _rng.nextInt(256)));

String toHex(List<int> b) =>
    b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

final _hexRe = RegExp(r'^([0-9a-f]{2})*$');

Uint8List fromHex(String s) {
  if (!_hexRe.hasMatch(s)) throw const FormatException('not lowercase hex');
  return Uint8List.fromList([
    for (var i = 0; i < s.length; i += 2)
      int.parse(s.substring(i, i + 2), radix: 16),
  ]);
}

bool isKeyHex(String s) => s.length == 64 && _hexRe.hasMatch(s);

/// secp256k1 key pair used for mailboxes and one-time event signatures.
class NostrKey {
  NostrKey(this.priv, this.pub);

  factory NostrKey.fromPrivate(String priv) {
    final d = BigInt.parse(priv, radix: 16);
    if (!isKeyHex(priv) || d <= BigInt.zero || d >= _curve.n) {
      throw const FormatException('bad private key');
    }
    return NostrKey(priv, bip340.getPublicKey(priv));
  }

  factory NostrKey.generate() {
    while (true) {
      final p = toHex(randomBytes(32));
      final d = BigInt.parse(p, radix: 16);
      if (d > BigInt.zero && d < _curve.n) {
        return NostrKey(p, bip340.getPublicKey(p));
      }
    }
  }

  final String priv;
  final String pub;
}

class NostrEvent {
  NostrEvent({
    required this.id,
    required this.pubkey,
    required this.createdAt,
    required this.kind,
    required this.tags,
    required this.content,
    required this.sig,
  });

  factory NostrEvent.sign(
    NostrKey key, {
    required int kind,
    required int createdAt,
    required List<List<String>> tags,
    required String content,
  }) {
    final id = _hash(key.pub, createdAt, kind, tags, content);
    return NostrEvent(
      id: id,
      pubkey: key.pub,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content,
      sig: bip340.sign(key.priv, id, toHex(randomBytes(32))),
    );
  }

  factory NostrEvent.fromJson(Map<String, dynamic> j) => NostrEvent(
    id: j['id'] as String,
    pubkey: j['pubkey'] as String,
    createdAt: j['created_at'] as int,
    kind: j['kind'] as int,
    tags: [
      for (final t in j['tags'] as List)
        [for (final v in t as List) v as String],
    ],
    content: j['content'] as String,
    sig: j['sig'] as String,
  );

  final String id;
  final String pubkey;
  final int createdAt;
  final int kind;
  final List<List<String>> tags;
  final String content;
  final String sig;

  static String _hash(
    String pub,
    int at,
    int kind,
    List<List<String>> tags,
    String content,
  ) => sha256
      .convert(utf8.encode(jsonEncode([0, pub, at, kind, tags, content])))
      .toString();

  /// The id is the hash of the contents, so a relay cannot reuse a real id for
  /// a forged event in order to suppress the original.
  bool get idIsValid =>
      isKeyHex(id) && id == _hash(pubkey, createdAt, kind, tags, content);

  bool get signatureIsValid {
    try {
      return idIsValid && bip340.verify(pubkey, id, sig);
    } catch (_) {
      return false;
    }
  }

  String? tag(String name) {
    for (final t in tags) {
      if (t.length > 1 && t[0] == name) return t[1];
    }
    return null;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'pubkey': pubkey,
    'created_at': createdAt,
    'kind': kind,
    'tags': tags,
    'content': content,
    'sig': sig,
  };
}

/// NIP-44 version 2. Checked against the official test vectors.
/// RFC 8439, without authentication. Applying it twice gives the input back.
Uint8List chacha20(Uint8List key, Uint8List nonce, Uint8List data) {
  final e = ChaCha7539Engine()
    ..init(true, ParametersWithIV(KeyParameter(key), nonce));
  final out = Uint8List(data.length);
  e.processBytes(data, 0, data.length, out, 0);
  return out;
}

class Nip44 {
  static const maxPlaintext = 65535;

  static Uint8List conversationKey(String priv, String pub) {
    if (!isKeyHex(pub)) throw const FormatException('bad public key');
    final d = BigInt.parse(priv, radix: 16);
    if (d <= BigInt.zero || d >= _curve.n) {
      throw const FormatException('bad private key');
    }
    final x = BigInt.parse(pub, radix: 16);
    final p = BigInt.parse(
      'fffffffffffffffffffffffffffffffffffffffffffffffffffffffefffffc2f',
      radix: 16,
    );
    if (x >= p) throw const FormatException('bad public key');
    // Reject x values that are not on the curve.
    final y2 = (x.modPow(BigInt.from(3), p) + BigInt.from(7)) % p;
    final y = y2.modPow((p + BigInt.one) >> 2, p);
    if (y * y % p != y2) throw const FormatException('point not on curve');
    final shared = (_curve.curve.createPoint(x, y) * d)!;
    final sx = shared.x!.toBigInteger()!.toRadixString(16).padLeft(64, '0');
    return _hmac(utf8.encode('nip44-v2'), fromHex(sx));
  }

  static Uint8List _hmac(List<int> key, List<int> data) =>
      Uint8List.fromList(Hmac(sha256, key).convert(data).bytes);

  static (Uint8List, Uint8List, Uint8List) _messageKeys(
    Uint8List conversation,
    Uint8List nonce,
  ) {
    final out = BytesBuilder();
    var prev = <int>[];
    for (var i = 1; out.length < 76; i++) {
      prev = _hmac(conversation, [...prev, ...nonce, i]);
      out.add(prev);
    }
    final b = out.toBytes();
    return (b.sublist(0, 32), b.sublist(32, 44), b.sublist(44, 76));
  }

  static int paddedLength(int len) {
    if (len <= 32) return 32;
    final next = 1 << (len - 1).bitLength;
    final chunk = next <= 256 ? 32 : next ~/ 8;
    return chunk * (((len - 1) ~/ chunk) + 1);
  }

  static String encrypt(
    String plaintext,
    Uint8List conversation, {
    Uint8List? nonce,
  }) {
    final text = utf8.encode(plaintext);
    if (text.isEmpty || text.length > maxPlaintext) {
      throw ArgumentError('plaintext must be 1 to $maxPlaintext bytes');
    }
    final n = nonce ?? randomBytes(32);
    final (key, iv, mac) = _messageKeys(conversation, n);
    final padded = Uint8List(2 + paddedLength(text.length))
      ..[0] = text.length >> 8
      ..[1] = text.length & 0xff
      ..setAll(2, text);
    final ct = chacha20(key, iv, padded);
    return base64.encode([
      2,
      ...n,
      ...ct,
      ..._hmac(mac, [...n, ...ct]),
    ]);
  }

  static String decrypt(String payload, Uint8List conversation) {
    if (payload.length < 132 || payload.length > 87472) {
      throw const FormatException('bad payload size');
    }
    final b = base64.decode(payload);
    if (b.length < 99 || b[0] != 2) throw const FormatException('bad payload');
    final nonce = b.sublist(1, 33);
    final ct = b.sublist(33, b.length - 32);
    final tag = b.sublist(b.length - 32);
    final (key, iv, macKey) = _messageKeys(conversation, nonce);
    final want = _hmac(macKey, [...nonce, ...ct]);
    var diff = 0;
    for (var i = 0; i < 32; i++) {
      diff |= want[i] ^ tag[i];
    }
    if (diff != 0) throw const FormatException('bad mac');
    final padded = chacha20(key, iv, ct);
    final len = (padded[0] << 8) | padded[1];
    if (len == 0 || padded.length != 2 + paddedLength(len)) {
      throw const FormatException('bad padding');
    }
    return utf8.decode(padded.sublist(2, 2 + len));
  }
}

/// How long relays are asked to keep an undelivered message.
const relayRetention = Duration(days: 14);

/// Timestamps are moved up to this far into the past so stored events do not
/// record when a message was really sent.
const timestampJitter = Duration(days: 2);

int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// Seals [plaintext] for [mailbox], signed by a key that is used only once.
NostrEvent wrap(String plaintext, String mailbox) {
  final once = NostrKey.generate();
  return envelope(
    Nip44.encrypt(plaintext, Nip44.conversationKey(once.priv, mailbox)),
    mailbox,
    once: once,
  );
}

/// An event for [mailbox] with [content] that is already encrypted.
NostrEvent envelope(String content, String mailbox, {NostrKey? once}) {
  final now = _nowSeconds();
  return NostrEvent.sign(
    once ?? NostrKey.generate(),
    kind: giftWrapKind,
    createdAt: now - _rng.nextInt(timestampJitter.inSeconds),
    tags: [
      ['p', mailbox],
      ['expiration', '${now + relayRetention.inSeconds}'],
    ],
    content: content,
  );
}

String unwrap(NostrEvent e, String mailboxPriv) =>
    Nip44.decrypt(e.content, Nip44.conversationKey(mailboxPriv, e.pubkey));

NostrEvent authEvent(NostrKey key, String relay, String challenge) =>
    NostrEvent.sign(
      key,
      kind: authKind,
      createdAt: _nowSeconds(),
      tags: [
        ['relay', relay],
        ['challenge', challenge],
      ],
      content: '',
    );
