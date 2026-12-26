import 'dart:io';

import 'package:burrow/core/relay_pool.dart';
import 'package:flutter_test/flutter_test.dart';

import 'harness.dart';

/// Passes traffic on until told to go silent, like a mobile network that has
/// forgotten a connection without closing it.
class Tunnel {
  Tunnel._(this._server);
  final ServerSocket _server;

  /// Affects only the first connection.
  var silent = false;
  int connections = 0;
  String get url => 'ws://127.0.0.1:${_server.port}';

  static Future<Tunnel> to(int port) async {
    final t = Tunnel._(await ServerSocket.bind('127.0.0.1', 0));
    addTearDown(t._server.close);
    t._server.listen((a) async {
      final first = ++t.connections == 1;
      final b = await Socket.connect('127.0.0.1', port);
      var cut = false;
      void pipe(Socket from, Socket to) => from.listen(
        (d) {
          if (first && t.silent) cut = true;
          if (!cut) to.add(d);
        },
        onDone: to.destroy,
        onError: (_) => to.destroy(),
      );
      pipe(a, b);
      pipe(b, a);
    });
    return t;
  }
}

void main() {
  test('waking finds out that a connection has died silently', () async {
    RelayPool.probeAfter = Duration.zero;
    addTearDown(() => RelayPool.probeAfter = const Duration(seconds: 20));
    final relay = await startRelay();
    final tunnel = await Tunnel.to(relay.port);
    final a = Device('A', [tunnel.url]), b = Device('B', [relay.url]);
    await befriend(a, b);
    a.engine.setBackground(true);

    // A healthy connection is left alone.
    a.engine.wake();
    await Future<void>.delayed(const Duration(seconds: 9));
    // One for each phone, since B delivers to A's relay.
    expect(tunnel.connections, 2);

    tunnel.silent = true;
    await b.engine.sendText(a.engine.me, 'hello?');
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(a.texts(b.engine.me), isEmpty);
    a.engine.wake();
    await until(
      () => a.texts(b.engine.me).contains('hello?'),
      limit: const Duration(seconds: 15),
    );
    expect(tunnel.connections, 3);
  }, tags: 'slow');
}
