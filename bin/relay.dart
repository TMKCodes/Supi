import 'dart:io';

import 'package:burrow/core/mini_relay.dart';

/// Usage: dart run bin/relay.dart [port] [database file] [call port]
///
/// With a call port (UDP, usually 3478), the relay also passes on calls between
/// phones that cannot reach each other directly.
Future<void> main(List<String> args) async {
  final relay = await MiniRelay.start(
    address: InternetAddress.anyIPv4,
    port: args.isEmpty ? 7447 : int.parse(args[0]),
    path: args.length > 1 ? args[1] : 'relay.db',
    forwardPort: args.length > 2 ? int.parse(args[2]) : null,
  );
  stdout.writeln('Relay listening on port ${relay.port}');
  final calls = relay.forwarder;
  if (calls != null) {
    stdout.writeln('Passing on calls on UDP port ${calls.port}');
  }
}
