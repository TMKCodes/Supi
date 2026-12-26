import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import 'core/nostr.dart';
import 'core/safe.dart';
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
  await Safe.chip?.keepOnly(null);
}

/// See Chip.kt.
class PhoneChip implements Chip {
  @override
  Future<({String name, int rounds})> make() async {
    final m = (await system.invokeMapMethod<String, Object>('chipMake'))!;
    return (name: m['name']! as String, rounds: m['rounds']! as int);
  }

  @override
  Future<Uint8List> run(String name, Uint8List input, int rounds) async =>
      (await system.invokeMethod<Uint8List>('chipRun', {
        'name': name,
        'input': input,
        'rounds': rounds,
      }))!;

  @override
  Future<void> keepOnly(String? name) =>
      system.invokeMethod<void>('chipKeep', name);
}

/// Pickers and players leave unencrypted copies in the app's cache.
Future<void> clearCache() async {
  try {
    final dir = await getTemporaryDirectory();
    for (final f in dir.listSync()) {
      f.deleteSync(recursive: true);
    }
  } catch (_) {
    // Something is still in use. The next lock tries again.
  }
}

/// The Android side, see Core.kt.
const system = MethodChannel('burrow/system');

/// Blocks screenshots and the preview in the recent apps list on Android.
Future<void> setSecureScreen(bool on) async {
  if (!Platform.isAndroid) return;
  await system.invokeMethod<void>('secure', on);
}
