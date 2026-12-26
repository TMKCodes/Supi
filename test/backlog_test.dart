import 'package:burrow/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

void main() {
  test(
    'a backlog larger than one relay page arrives complete',
    () async {
      final relay = await startRelay();
      final a = Device('A', [relay.url]), b = Device('B', [relay.url]);
      await befriend(a, b);
      final toA = a.engine.me, toB = b.engine.me;
      await b.goOffline();
      late String last;
      for (var i = 0; i < 450; i++) {
        last = await a.engine.sendText(toB, '$i');
      }
      await until(
        () => a.engine.message(last)!.status == Delivery.sent,
        limit: const Duration(seconds: 60),
      );
      b.comeOnline();
      await until(
        () => b.texts(toA).length == 450,
        limit: const Duration(seconds: 40),
      );
      expect(b.texts(toA), [for (var i = 0; i < 450; i++) '$i']);
    },
    timeout: const Timeout(Duration(minutes: 2)),
    tags: 'slow',
  );
}
