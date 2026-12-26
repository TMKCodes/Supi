import 'dart:io';

import 'core/move.dart';
import 'core/store.dart';
import 'main.dart';
import 'platform.dart';

/// Gives this device's account to another one.
class LeavingApp implements Leaving {
  LeavingApp(this._session, this._passphrase);

  final Session _session;
  final String? _passphrase;

  @override
  Future<Cargo> pack() async {
    final key = _passphrase == null ? null : _session.engine!.safe.takeAlong();
    await _session.stop();
    final (file, dbKey) = await databaseAsIs();
    // Closing puts everything into the one file. This makes sure of it.
    final db = openEncrypted(file.path, dbKey);
    try {
      final r = db.select('PRAGMA wal_checkpoint(TRUNCATE)').first;
      if (r.values.first != 0) throw StateError('still in use');
    } finally {
      db.close();
    }
    return Cargo(file, dbKey, passphrase: _passphrase, safeKey: key);
  }

  @override
  Future<void> resume() => _session.load();

  @override
  Future<void> retire() async {
    final db = await openDatabase();
    try {
      db.put('moved', '1');
    } finally {
      db.close();
    }
  }

  @override
  Future<void> erase() => _session.erase();
}

/// Takes in the account of another device.
class ArrivingApp implements Arriving {
  ArrivingApp(this._session);

  final Session _session;

  @override
  Future<File> stage() => arrivingFile();

  @override
  Future<void> install(Cargo c) async {
    await _session.stop();
    try {
      await replaceDatabase(c.file, c.key);
    } finally {
      await _session.load();
    }
  }
}
