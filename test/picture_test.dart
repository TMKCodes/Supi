import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/media.dart';
import 'package:burrow/core/store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'harness.dart';

Uint8List pic(int shade, {int side = pictureSide}) => img.encodeJpg(
  img.fill(
    img.Image(width: side, height: side),
    color: img.ColorRgb8(shade, 0, 0),
  ),
);

/// Close to the largest that is allowed.
Uint8List largest() {
  final r = Random(1);
  final i = img.Image(width: pictureSide, height: pictureSide);
  for (final p in i) {
    p.setRgb(r.nextInt(256), r.nextInt(256), r.nextInt(256));
  }
  for (var q = 60; ; q--) {
    final j = img.encodeJpg(i, quality: q);
    if (j.length <= maxPictureBytes) return j;
  }
}

void main() {
  test('reaches old and new contacts, changes and goes away', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]),
        b = Device('B', [relay.url]),
        c = Device('C', [relay.url]),
        d = Device('D', [relay.url]);
    await befriend(a, b);
    final id = a.engine.me;
    final one = largest();
    expect(one.length, greaterThan(15000));
    await a.engine.setPicture(one);
    expect(a.engine.picture(id), one);
    await until(() => b.engine.picture(id) != null);
    expect(b.engine.picture(id), one);
    for (final e in relay.dump()) {
      expect(e.length, lessThan(65536));
    }

    // Both the inviter and the invited person pass their picture on.
    await befriend(a, c);
    await befriend(d, a);
    await until(
      () => c.engine.picture(id) != null && d.engine.picture(id) != null,
    );

    final two = pic(200);
    await a.engine.setPicture(two);
    await until(
      () => base64.encode(b.engine.picture(id)!) == base64.encode(two),
    );
    await a.engine.setPicture(null);
    await until(() => b.engine.picture(id) == null);
    expect(a.engine.picture(id), isNull);
    // Nothing of it appears as a message.
    expect(b.texts(id), isEmpty);
    expect(b.engine.chat(id)!.unread, 0);

    await a.engine.setPicture(two);
    await until(() => b.engine.picture(id) != null);
    await b.goOffline();
    b.comeOnline();
    expect(b.engine.picture(id), two);
    await b.engine.removeContact(id);
    expect(b.engine.picture(id), isNull);
  });

  test('unsuitable and outdated pictures are ignored', () async {
    final relay = await startRelay();
    final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    final id = a.engine.me;
    expect(() => a.engine.setPicture(pic(1, side: 300)), throwsArgumentError);
    expect(() => a.engine.setPicture(Uint8List(100)), throwsArgumentError);
    await a.engine.setPicture(pic(9));
    await until(() => b.engine.picture(id) != null);
    final good = b.engine.picture(id);

    // Change messages on their way out, as a modified app could.
    Future<void> forge(String change) async {
      await a.goOffline();
      a.engine = Engine.load(openEncrypted(a.path, a.key))!;
      await a.engine.setPicture(pic(99));
      a.engine.db.execute(
        "UPDATE outbox SET payload = $change WHERE payload LIKE '%\"picture\"%'",
      );
      await a.engine.close();
      a.comeOnline();
      final text = 'after ${change.hashCode}';
      await a.engine.sendText(b.engine.me, text);
      await until(() => b.texts(id).contains(text));
    }

    await forge("json_set(payload, '\$.v', 5)");
    expect(b.engine.picture(id), good);
    await forge(
      "json_set(payload, '\$.jpg', '${base64.encode(pic(1, side: 300))}')",
    );
    expect(b.engine.picture(id), good);
  });
}
