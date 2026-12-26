import 'dart:convert';
import 'dart:typed_data';

import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import 'nostr.dart';
import 'relay_pool.dart';

/// A one-time contact card. It carries the keys that other messengers fetch
/// from a central directory, so no directory is needed. Everything in it is
/// signed by the inviter's identity key.
class Invite {
  Invite._({
    required this.identity,
    required this.registration,
    required this.preKeyId,
    required this.preKey,
    required this.signedPreKeyId,
    required this.signedPreKey,
    required this.signedPreKeySig,
    required this.mailbox,
    required this.expires,
    required this.name,
    required this.relays,
    required this.code,
    required this.account,
  });

  static const prefix = 'supi:';
  static const maxRelays = 5;

  final IdentityKey identity;
  final int registration;
  final int preKeyId;
  final ECPublicKey preKey;
  final int signedPreKeyId;
  final ECPublicKey signedPreKey;
  final Uint8List signedPreKeySig;
  final String mailbox;
  final int expires;
  final String name;
  final List<String> relays;
  final String code;

  /// Whom it leads to. Differs from [id] when a linked device made it.
  final String account;

  String get id => toHex(identity.serialize());

  /// What the main device signs about a linked one.
  static String certified(String account, String device) =>
      'supi member 1|$account|$device';
  bool get isExpired => DateTime.now().millisecondsSinceEpoch > expires;

  /// Relays that are not on the built-in list. Their operators would learn the
  /// recipient's IP address, so the interface points them out.
  List<String> get unknownRelays => [
    for (final r in relays)
      if (!publicRelays.contains(r)) r,
  ];

  static String create({
    required IdentityKeyPair identity,
    required int registration,
    required PreKeyRecord preKey,
    required SignedPreKeyRecord signedPreKey,
    required String mailbox,
    required int expires,
    required String name,
    required List<String> relays,
    ({String account, String cert})? linked,
  }) {
    final b = BytesBuilder();
    void u32(int v) =>
        b.add((ByteData(4)..setUint32(0, v)).buffer.asUint8List());
    void str(String s) {
      final e = utf8.encode(s);
      b
        ..addByte(e.length)
        ..add(e);
    }

    b.addByte(linked == null ? 1 : 2);
    b.add(identity.getPublicKey().serialize());
    u32(registration);
    u32(preKey.id);
    b.add(preKey.getKeyPair().publicKey.serialize());
    u32(signedPreKey.id);
    b.add(signedPreKey.getKeyPair().publicKey.serialize());
    b.add(signedPreKey.signature);
    b.add(fromHex(mailbox));
    u32(expires ~/ 1000);
    str(name);
    b.addByte(relays.length);
    relays.forEach(str);
    if (linked != null) {
      b
        ..add(fromHex(linked.account))
        ..add(base64.decode(linked.cert));
    }
    final body = b.toBytes();
    final sig = Curve.calculateSignature(identity.getPrivateKey(), body);
    return prefix + base64Url.encode([...body, ...sig]).replaceAll('=', '');
  }

  /// Throws [FormatException] unless the code is complete and untampered.
  /// Invites made under the app's first name still work.
  static Invite parse(String text) {
    final m = RegExp(r'(?:supi|burrow):([A-Za-z0-9_-]+)').firstMatch(text);
    if (m == null) throw const FormatException('not an invite');
    try {
      final raw = base64Url.decode(base64Url.normalize(m[1]!));
      final body = raw.sublist(0, raw.length - 64);
      final sig = raw.sublist(raw.length - 64);
      var at = 0;
      Uint8List take(int n) => body.sublist(at, at += n);
      int u32() => ByteData.sublistView(take(4)).getUint32(0);
      String str() => utf8.decode(take(take(1)[0]));

      final version = take(1)[0];
      if (version != 1 && version != 2) {
        throw const FormatException('unsupported version');
      }
      final identity = IdentityKey.fromBytes(take(33), 0);
      if (!Curve.verifySignature(identity.publicKey, body, sig)) {
        throw const FormatException('bad signature');
      }
      // Comes last, but decides who this is.
      var account = toHex(identity.serialize());
      final end = version == 1 ? body.length : body.length - 97;
      if (version == 2) {
        final key = IdentityKey.fromBytes(body.sublist(end, end + 33), 0);
        if (!Curve.verifySignature(
          key.publicKey,
          Uint8List.fromList(
            utf8.encode(certified(toHex(key.serialize()), account)),
          ),
          body.sublist(end + 33),
        )) {
          throw const FormatException('not a device of this account');
        }
        account = toHex(key.serialize());
      }
      final invite = Invite._(
        account: account,
        identity: identity,
        registration: u32(),
        preKeyId: u32(),
        preKey: Curve.decodePoint(take(33), 0),
        signedPreKeyId: u32(),
        signedPreKey: Curve.decodePoint(take(33), 0),
        signedPreKeySig: take(64),
        mailbox: toHex(take(32)),
        expires: u32() * 1000,
        name: str(),
        relays: [
          for (var i = take(1)[0]; i > 0; i--) normalizeRelay(str()) ?? '',
        ],
        code: prefix + m[1]!,
      );
      if (at != end ||
          invite.relays.isEmpty ||
          invite.relays.length > maxRelays ||
          invite.relays.contains('')) {
        throw const FormatException('bad invite');
      }
      return invite;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('damaged invite');
    }
  }

  PreKeyBundle get bundle => PreKeyBundle(
    registration,
    1,
    preKeyId,
    preKey,
    signedPreKeyId,
    signedPreKey,
    // Verification modifies the signature it is given, so hand over a copy.
    Uint8List.fromList(signedPreKeySig),
    identity,
  );
}
