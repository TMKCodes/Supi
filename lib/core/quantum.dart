import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pqcrypto/pqcrypto.dart' show PqcKem;

import 'nostr.dart';

/// A second layer around the Signal messages, for the day a quantum computer
/// can break elliptic curves. Its keys come from ML-KEM-1024 (FIPS 203).
///
/// It is only ever added on the outside. Reading a message takes breaking both
/// this and Signal, so a flaw here cannot make things worse than without it.
abstract final class Quantum {
  static (Uint8List pub, Uint8List priv) generate() =>
      PqcKem.kyber1024.generateKeyPair();

  static (Uint8List ct, Uint8List shared) encapsulate(Uint8List pub) =>
      PqcKem.kyber1024.encapsulate(pub);

  static Uint8List decapsulate(Uint8List priv, Uint8List ct) =>
      PqcKem.kyber1024.decapsulate(priv, ct);

  /// Short name for a public key or an encapsulation.
  static String idOf(Uint8List b) =>
      toHex(sha256.convert(b).bytes.sublist(0, 8));

  /// The key for a period of the conversation. It also depends on the key of
  /// the period before, [base], so an attacker has to break every exchange.
  static Uint8List epochKey({
    required Uint8List shared,
    required Uint8List? base,
    required String asker,
    required String answerer,
    required Uint8List pub,
    required Uint8List ct,
  }) => hkdf(
    ikm: shared,
    salt: base ?? Uint8List(32),
    info: [
      ...utf8.encode('burrow pq epoch 1|$asker|$answerer|'),
      ...sha256.convert(pub).bytes,
      ...sha256.convert(ct).bytes,
    ],
    length: 32,
  );

  static const overhead = 64;

  /// ChaCha20, then HMAC-SHA256 over everything. Each call derives fresh keys
  /// from 32 random bytes, so a nonce is never used twice. [context] is not
  /// sent, but has to be the same when opening.
  static Uint8List seal(Uint8List key, String context, List<int> plain) {
    final salt = randomBytes(32);
    final (cipherKey, nonce, macKey) = _keys(key, salt);
    final ct = chacha20(cipherKey, nonce, Uint8List.fromList(plain));
    return Uint8List.fromList([
      ...salt,
      ...ct,
      ..._tag(macKey, context, salt, ct),
    ]);
  }

  /// Throws when anything was changed.
  static Uint8List open(Uint8List key, String context, Uint8List sealed) {
    if (sealed.length < overhead) throw const FormatException('too short');
    final salt = sealed.sublist(0, 32);
    final ct = sealed.sublist(32, sealed.length - 32);
    final (cipherKey, nonce, macKey) = _keys(key, salt);
    final want = _tag(macKey, context, salt, ct);
    var difference = 0;
    for (var i = 0; i < 32; i++) {
      difference |= want[i] ^ sealed[sealed.length - 32 + i];
    }
    if (difference != 0) throw const FormatException('bad tag');
    return chacha20(cipherKey, nonce, ct);
  }

  static (Uint8List, Uint8List, Uint8List) _keys(
    Uint8List key,
    Uint8List salt,
  ) {
    final k = hkdf(
      ikm: key,
      salt: salt,
      info: utf8.encode('burrow pq message 1'),
      length: 76,
    );
    return (k.sublist(0, 32), k.sublist(32, 44), k.sublist(44));
  }

  static List<int> _tag(
    Uint8List macKey,
    String context,
    Uint8List salt,
    Uint8List ct,
  ) {
    // The length in front keeps context and salt from running together.
    final c = utf8.encode(context);
    return Hmac(
      sha256,
      macKey,
    ).convert([c.length >> 8, c.length & 0xff, ...c, ...salt, ...ct]).bytes;
  }

  /// RFC 5869 with SHA-256.
  static Uint8List hkdf({
    required Uint8List ikm,
    required Uint8List salt,
    required List<int> info,
    required int length,
  }) {
    final expand = Hmac(sha256, Hmac(sha256, salt).convert(ikm).bytes);
    final out = BytesBuilder();
    var last = <int>[];
    for (var i = 1; out.length < length; i++) {
      last = expand.convert([...last, ...info, i]).bytes;
      out.add(last);
    }
    return out.toBytes().sublist(0, length);
  }
}
