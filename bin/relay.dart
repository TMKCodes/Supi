import 'dart:io';

import 'package:burrow/core/mini_relay.dart';

/// Usage: dart run bin/relay.dart [port] [database file]
Future<void> main(List<String> args) async {
  final relay = await MiniRelay.start(
    address: InternetAddress.anyIPv4,
    port: args.isEmpty ? 7447 : int.parse(args[0]),
    path: args.length > 1 ? args[1] : 'relay.db',
  );
  stdout.writeln('Relay listening on port ${relay.port}');
}
