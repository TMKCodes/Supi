import 'dart:convert';
import 'dart:io';

import 'package:burrow/core/nostr.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final v2 =
      (jsonDecode(File('test/nip44.vectors.json').readAsStringSync())
              as Map)['v2']
          as Map;
  final valid = v2['valid'] as Map, invalid = v2['invalid'] as Map;

  test('conversation keys', () {
    for (final v in valid['get_conversation_key'] as List) {
      expect(
        toHex(Nip44.conversationKey(v['sec1'], v['pub2'])),
        v['conversation_key'],
      );
    }
    for (final v in invalid['get_conversation_key'] as List) {
      expect(
        () => Nip44.conversationKey(v['sec1'], v['pub2']),
        throwsFormatException,
        reason: v['note'],
      );
    }
  });

  test('padding', () {
    for (final v in valid['calc_padded_len'] as List) {
      expect(Nip44.paddedLength(v[0]), v[1]);
    }
  });

  test('encrypt and decrypt', () {
    for (final v in valid['encrypt_decrypt'] as List) {
      final key = fromHex(v['conversation_key']);
      expect(
        Nip44.encrypt(v['plaintext'], key, nonce: fromHex(v['nonce'])),
        v['payload'],
      );
      expect(Nip44.decrypt(v['payload'], key), v['plaintext']);
    }
    for (final v in valid['encrypt_decrypt_long_msg'] as List) {
      final key = fromHex(v['conversation_key']);
      final text = (v['pattern'] as String) * (v['repeat'] as int);
      final out = Nip44.encrypt(text, key, nonce: fromHex(v['nonce']));
      expect(sha256.convert(utf8.encode(out)).toString(), v['payload_sha256']);
      expect(Nip44.decrypt(out, key), text);
    }
  });

  test('rejects tampered payloads', () {
    for (final v in invalid['decrypt'] as List) {
      expect(
        () => Nip44.decrypt(v['payload'], fromHex(v['conversation_key'])),
        throwsFormatException,
        reason: v['note'],
      );
    }
  });

  test('wrap hides the sender and is unreadable to others', () {
    final box = NostrKey.generate();
    final a = wrap('hi', box.pub), b = wrap('hi', box.pub);
    expect(a.signatureIsValid, isTrue);
    expect(a.pubkey, isNot(b.pubkey));
    expect(unwrap(a, box.priv), 'hi');
    expect(() => unwrap(a, NostrKey.generate().priv), throwsFormatException);
  });
}
