import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import 'core/nostr.dart';
import 'core/store.dart';

const _storage = FlutterSecureStorage(
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  ),
);

/// The encrypted data exists but its key is gone, so it cannot be opened.
class KeyMissing implements Exception {}

Future<File> _file() async =>
    File(p.join((await getApplicationSupportDirectory()).path, 'burrow.db'));

Future<Database> openDatabase() async {
  final file = await _file();
  var key = await _storage.read(key: 'db');
  if (key == null) {
    if (file.existsSync()) throw KeyMissing();
    key = base64.encode(randomBytes(32));
    await _storage.write(key: 'db', value: key);
  }
  file.parent.createSync(recursive: true);
  return openEncrypted(file.path, base64.decode(key));
}

/// Only called after the user confirms starting over.
Future<void> eraseEverything() async {
  final path = (await _file()).path;
  for (final suffix in ['', '-wal', '-shm', '-journal']) {
    final f = File('$path$suffix');
    if (f.existsSync()) f.deleteSync();
  }
  await _storage.delete(key: 'db');
}

/// The Android side, see Core.kt.
const system = MethodChannel('burrow/system');

/// Blocks screenshots and the preview in the recent apps list on Android.
Future<void> setSecureScreen(bool on) async {
  if (!Platform.isAndroid) return;
  await system.invokeMethod<void>('secure', on);
}
