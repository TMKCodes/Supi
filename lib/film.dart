import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'core/engine.dart';
import 'core/large.dart';
import 'core/media.dart';
import 'core/nostr.dart';
import 'platform.dart';

/// Why a video cannot be sent, in words for the user.
class FilmProblem implements Exception {
  const FilmProblem(this.text);

  final String text;
}

/// The Android side, see Film.kt.
class Film {
  /// Only Android can make videos smaller so far.
  static bool get supported => Platform.isAndroid;

  /// There is no player for Linux that takes a video from memory.
  static bool get plays => !(onDesktop && Platform.isLinux);

  /// From 0 to 100 while [prepare] works.
  static void Function(int percent)? onProgress;

  /// Records the video at [path] again at a size that can be sent, which also
  /// leaves out where it was taken. The caller deletes the file that comes back.
  static Future<(Media, File)> prepare(String path) async {
    final m = (await system.invokeMapMethod<String, Object?>('film', {
      'path': path,
      'limit': maxLargeBytes,
    }))!;
    final file = File(m['path']! as String);
    final still = m['still'] as Uint8List?;
    return (
      Media(
        kind: MediaKind.video,
        name: 'video.mp4',
        size: await file.length(),
        width: m['width']! as int,
        height: m['height']! as int,
        seconds: m['seconds']! as int,
        poster: still != null && isPoster(still) ? still : null,
      ),
      file,
    );
  }

  static Future<void> stop() => system.invokeMethod<void>('filmStop');
}

/// Hands a stored video or voice message to the system's player piece by piece,
/// so that it never lies unencrypted in a file. Players only take files and addresses, so this
/// answers on an address inside this device. Other apps can reach that, but do not
/// know the random path.
class FilmServer {
  FilmServer._(this._server, this._read, this._size, this._type, this._path) {
    _server.listen((q) => unawaited(_answer(q).catchError((Object _) {})));
  }

  static Future<FilmServer> open(Engine engine, String id, int size) async =>
      FilmServer._(
        await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
        (start, end) => readAll(engine, id, start, end),
        size,
        ContentType('video', 'mp4'),
        '/${toHex(randomBytes(32))}',
      );

  static Future<FilmServer> sound(Uint8List bytes) async => FilmServer._(
    await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    (start, end) => Stream.value(Uint8List.sublistView(bytes, start, end)),
    bytes.length,
    ContentType('audio', 'aac'),
    // Some players tell the kind by the ending.
    '/${toHex(randomBytes(32))}.aac',
  );

  final HttpServer _server;
  final Stream<Uint8List> Function(int start, int end) _read;
  final int _size;
  final ContentType _type;
  final String _path;

  Uri get address => Uri.parse('http://127.0.0.1:${_server.port}$_path');

  Future<void> _answer(HttpRequest q) async {
    final r = q.response;
    if (q.uri.path != _path || (q.method != 'GET' && q.method != 'HEAD')) {
      r.statusCode = HttpStatus.notFound;
      return r.close();
    }
    var start = 0, end = _size;
    final range = RegExp(r'^bytes=(\d*)-(\d*)$')
        .firstMatch(q.headers.value(HttpHeaders.rangeHeader) ?? '');
    if (range != null) {
      final from = int.tryParse(range[1]!), to = int.tryParse(range[2]!);
      if (from != null) {
        start = from;
        if (to != null) end = min(_size, to + 1);
      } else if (to != null) {
        start = max(0, _size - to);
      }
      if (start >= end) {
        r.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        r.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$_size');
        return r.close();
      }
      r.statusCode = HttpStatus.partialContent;
      r.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-${end - 1}/$_size',
      );
    }
    r.headers
      ..contentType = _type
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.cacheControlHeader, 'no-store');
    r.contentLength = end - start;
    if (q.method == 'GET') await r.addStream(_read(start, end));
    await r.close();
  }

  Future<void> close() => _server.close(force: true);
}

/// Bytes [start] up to [end] of a large attachment, little by little.
Stream<Uint8List> readAll(Engine engine, String id, int start, int end) async* {
  while (start < end) {
    final part = await engine.readLarge(id, start, end);
    if (part == null) throw const FileSystemException('cannot be read');
    yield part;
    start += part.length;
  }
}
