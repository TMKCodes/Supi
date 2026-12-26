import 'dart:io';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/invite.dart';
import 'package:burrow/core/mini_relay.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' show Database;

/// A phone with its own encrypted database file.
class Device {
  Device(this.name, this.relays, {bool online = true}) {
    Engine.onError = (e, st) => fail('engine: $e\n$st');
    engine = Engine.create(_open(), name, relays: relays);
    if (online) engine.start();
    addTearDown(() async {
      if (!closed) await engine.close();
      dir.deleteSync(recursive: true);
    });
  }

  final String name;
  final List<String> relays;
  final dir = Directory.systemTemp.createTempSync('burrow_test');
  final key = randomBytes(32);
  late Engine engine;
  bool closed = false;

  String get path => '${dir.path}/db';
  Database _open() => openEncrypted(path, key);

  Future<void> goOffline() async {
    await engine.close();
    closed = true;
  }

  void comeOnline() {
    engine = Engine.load(_open())!..start();
    closed = false;
  }

  Message? newest(String chat) =>
      engine.messages(chat).where((m) => m.isLive).firstOrNull;

  List<String> texts(String chat) => [
    for (final m in engine.messages(chat, limit: 2000).reversed)
      if (m.kind == 'text') m.body,
  ];
}

Future<MiniRelay> startRelay({bool auth = true}) async {
  final r = await MiniRelay.start(requireAuth: auth);
  addTearDown(r.stop);
  return r;
}

Future<void> until(
  bool Function() ready, {
  String? reason,
  Duration limit = const Duration(seconds: 6),
}) async {
  final end = DateTime.now().add(limit);
  while (!ready()) {
    if (DateTime.now().isAfter(end)) fail('timed out: ${reason ?? ''}');
    await Future<void>.delayed(const Duration(milliseconds: 6));
  }
}

Future<void> befriend(Device a, Device b) async {
  final invite = Invite.parse(await a.engine.createInvite());
  await b.engine.acceptInvite(invite);
  await until(
    () => a.engine.contact(b.engine.me)?.name == b.name,
    reason: '${a.name} learns about ${b.name}',
  );
  await until(
    () =>
        a.engine.isQuantumSafe(b.engine.me) &&
        b.engine.isQuantumSafe(a.engine.me),
    reason: 'keys are exchanged',
  );
}
