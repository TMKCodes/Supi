import 'dart:io';

import 'package:burrow/core/engine.dart';
import 'package:burrow/core/invite.dart';
import 'package:burrow/core/mini_relay.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/core/safe.dart';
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

  Device._empty(this.name, this.relays) {
    addTearDown(() async {
      if (!closed) await engine.close();
      dir.deleteSync(recursive: true);
    });
    closed = true;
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

Future<MiniRelay> startRelay({bool auth = true, bool calls = false}) async {
  final r = await MiniRelay.start(
    requireAuth: auth,
    forwardPort: calls ? 0 : null,
  );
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

/// Takes the database back to version 4, before what people wrote was sealed.
void unseal(Database db) {
  db.execute('''
    DROP TABLE lists;
    DROP INDEX contacts_owner;
    ALTER TABLE contacts DROP COLUMN owner;
    DROP TABLE direct;
    DROP TRIGGER media_gone;
    DROP TABLE pieces;
    ALTER TABLE media DROP COLUMN root;
  ''');
  final s = Safe(db);
  for (final r in db.select('SELECT id, body FROM messages')) {
    db.execute('UPDATE messages SET body = ? WHERE id = ?', [
      s.openText('body ${r['id']}', r['body']),
      r['id'],
    ]);
  }
  for (final r in db.select('SELECT id, draft FROM chats')) {
    db.execute('UPDATE chats SET draft = ? WHERE id = ?', [
      s.openText('draft ${r['id']}', r['draft']),
      r['id'],
    ]);
  }
  for (final r in db.select('SELECT * FROM reactions')) {
    db.execute('UPDATE reactions SET emoji = ? WHERE msg = ? AND sender = ?', [
      s.openText('emoji ${r['msg']} ${r['sender']}', r['emoji']),
      r['msg'],
      r['sender'],
    ]);
  }
  for (final r in db.select('SELECT * FROM media')) {
    final m = r['msg'];
    db.execute(
      'UPDATE media SET info = ?, data = ?, sym = ?, box_priv = ? WHERE msg = ?',
      [
        s.openText('info $m', r['info']),
        s.openBlob('data $m', r['data']),
        s.openBlob('sym $m', r['sym']),
        r['box_priv'] == null ? null : s.openText('box_priv $m', r['box_priv']),
        m,
      ],
    );
  }
  for (final r in db.select('SELECT * FROM outbox WHERE closed = 1')) {
    db.execute('UPDATE outbox SET payload = ? WHERE id = ?', [
      s.openText('out ${r['contact']} ${r['pid']}', r['payload']),
      r['id'],
    ]);
  }
  db.execute('ALTER TABLE outbox DROP COLUMN closed');
  db.execute("DROP TABLE pens; DELETE FROM kv WHERE k LIKE 'safe.%'");
  db.execute('PRAGMA user_version = 4');
}

/// Another device for the account of [main], without the way it usually takes.
Future<Device> linked(Device main, String name) async {
  final n = Newcomer.make();
  final d = Device._empty(name, main.relays);
  final (id, key) = await main.engine.admitDevice(
    n.application(main.engine.me, name),
    thisName: 'Phone',
    copy: File(d.path),
    databaseKey: main.key,
  );
  d.key.setAll(0, key);
  final db = openEncrypted(d.path, d.key);
  n.moveIn(db);
  db.close();
  d.comeOnline();
  await main.engine.confirmDevice(id);
  return d;
}

/// Whether every device of [a] and every device of [b] has keys for each other.
Future<void> met(List<Device> all) => until(
  () => all.every(
    (x) => all.every(
      (y) =>
          x == y ||
          x.engine.db.select(
            'SELECT 1 FROM contacts c JOIN epochs e ON e.contact = c.id '
            'WHERE c.id = ? AND c.send_box IS NOT NULL',
            [y.engine.self],
          ).isNotEmpty,
    ),
  ),
  reason: 'all devices meet',
  limit: const Duration(seconds: 15),
);
