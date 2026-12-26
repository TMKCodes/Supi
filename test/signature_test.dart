import 'dart:typed_data';

import 'package:burrow/core/nostr.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

void main() {
  test('signatures verify reliably and reject changes', () {
    for (var i = 0; i < 400; i++) {
      final k = Curve.generateKeyPair();
      final msg = randomBytes(i);
      final sig = Curve.calculateSignature(k.privateKey, msg);
      bool check(Uint8List m, Uint8List s) =>
          Curve.verifySignature(k.publicKey, m, Uint8List.fromList(s));
      expect(check(msg, sig), isTrue, reason: 'round $i');
      expect(check(Uint8List.fromList([...msg, 0]), sig), isFalse);
      final bad = Uint8List.fromList(sig)..[i % 63] ^= 1;
      expect(check(msg, bad), isFalse, reason: 'round $i');
    }
  });
}
