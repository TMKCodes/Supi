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

/// Whether this is a computer. Tests run on one too, but act as a phone.
bool onDesktop =
    (Platform.isWindows || Platform.isLinux || Platform.isMacOS) &&
    !Platform.environment.containsKey('FLUTTER_TEST');

final onLinux = onDesktop && Platform.isLinux;

/// What the user calls the thing Supi runs on.
String get device => onDesktop ? 'computer' : 'phone';

/// What the user's other devices call this one.
String get deviceName => switch (Platform.operatingSystem) {
  'android' => 'Android phone',
  'ios' => 'iPhone',
  'windows' => 'Windows computer',
  'macos' => 'Mac',
  _ => 'Linux computer',
};

const _storage = FlutterSecureStorage(
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.first_unlock_this_device,
  ),
  // The other keychain is only for apps signed with a paid Apple account.
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);

/// The encrypted data exists but its key is gone, so it cannot be opened.
class KeyMissing implements Exception {}

Future<File> _file() async => File(
  p.join(
    // Windows may copy the usual folder to a company's server. This one stays.
    (Platform.isWindows
            ? await getApplicationCacheDirectory()
            : await getApplicationSupportDirectory())
        .path,
    'burrow.db',
  ),
);

/// The database file and its key, for moving to another device.
Future<(File, Uint8List)> databaseAsIs() async =>
    (await _file(), base64.decode((await _storage.read(key: 'db'))!));

/// Where a database from another device waits until it takes over.
Future<File> arrivingFile() async {
  final f = File('${(await _file()).path}.new');
  f.parent.createSync(recursive: true);
  return f;
}

/// Puts [file] in place of the empty database, which has to be closed.
Future<void> replaceDatabase(File file, Uint8List key) async {
  _deleteDatabase((await _file()).path);
  await _storage.write(key: 'db', value: base64.encode(key));
  file.renameSync((await _file()).path);
}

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

void _deleteDatabase(String path) {
  for (final suffix in ['', '-wal', '-shm', '-journal']) {
    final f = File('$path$suffix');
    if (f.existsSync()) f.deleteSync();
  }
}

/// Only called after the user confirms it, or has moved away. The key goes
/// first: without it the file is worthless, even if it cannot be deleted.
Future<void> eraseEverything() async {
  await _storage.delete(key: 'db');
  _deleteDatabase((await _file()).path);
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

/// Phones hand over a copy of what the user picked, which has to go. Computers
/// hand over the user's own file, which must stay.
Future<void> dropCopy(String path) async {
  if (onDesktop) return;
  try {
    await File(path).delete();
  } on FileSystemException {
    // Already gone.
  }
}

/// Pickers and players leave unencrypted copies in the app's cache.
Future<void> clearCache() async {
  // Computers have one such folder for all programs, and Supi puts nothing there.
  if (onDesktop) return;
  try {
    final dir = await getTemporaryDirectory();
    for (final f in dir.listSync()) {
      f.deleteSync(recursive: true);
    }
  } catch (_) {
    // Something is still in use. The next lock tries again.
  }
}

/// The system's side: Core.kt on Android, and the runner folders on computers.
const system = MethodChannel('burrow/system');

/// So that a phone does not fall asleep in the middle of something.
Future<void> keepScreenOn(bool on) async {
  if (!Platform.isAndroid) return;
  await system.invokeMethod<void>('bright', on);
}

final bool canBlockScreenshots =
    Platform.isAndroid || onDesktop && !Platform.isLinux;

/// Blocks screenshots, and on Android the preview in the recent apps list.
Future<void> setSecureScreen(bool on) async {
  if (!canBlockScreenshots) return;
  await system.invokeMethod<void>('secure', on);
}
