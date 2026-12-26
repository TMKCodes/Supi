import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'large.dart';
import 'nostr.dart';
import 'quantum.dart';

/// Photos, voice messages and files travel as sealed pieces in a mailbox of
/// their own. The key to that mailbox is sent inside the encrypted message.
const maxMediaBytes = 2 * 1024 * 1024;

/// Many relays refuse events over 64 KB. A piece this size stays below that
/// once it has been encrypted and encoded.
const pieceBytes = 30720 - Quantum.overhead;

/// Longest side, in pixels, that is accepted from other people. Decoding a huge
/// picture could exhaust the phone's memory.
const maxPhotoSide = 4096;

const maxVoiceSeconds = 300;
const voiceBars = 40;

/// Profile pictures travel inside an ordinary message, which has to stay below
/// the 64 KB that relays accept after being encoded twice.
const maxPictureBytes = 20000;
const pictureSide = 256;

bool isPicture(Uint8List b) {
  final size = jpegSize(b);
  return b.length <= maxPictureBytes && size == (pictureSide, pictureSide);
}

enum MediaKind { photo, voice, file, video }

/// What a message says about its attachment.
class Media {
  const Media({
    required this.kind,
    required this.name,
    required this.size,
    this.width = 0,
    this.height = 0,
    this.seconds = 0,
    this.bars = const [],
    this.poster,
    this.state = MediaState.ready,
  });

  final MediaKind kind;
  final String name;
  final int size;

  /// Photos and videos only.
  final int width, height;

  /// A still from a video, see [isPoster].
  final Uint8List? poster;

  /// Videos, and files too big for [maxMediaBytes], travel as in large.dart.
  bool get isLarge => kind == MediaKind.video || size > maxMediaBytes;

  /// Voice messages and videos only. [bars] are loudness values from 0 to 15.
  final int seconds;
  final List<int> bars;
  final MediaState state;

  Map<String, dynamic> toJson() => {
    'k': kind.name,
    'name': name,
    'size': size,
    if (kind == MediaKind.photo || kind == MediaKind.video) ...{
      'w': width,
      'h': height,
    },
    if (kind == MediaKind.video) 's': seconds,
    if (poster != null) 'still': base64.encode(poster!),
    if (kind == MediaKind.voice) ...{'s': seconds, 'bars': bars},
  };

  /// Everything here may come from someone else, so nothing is trusted.
  factory Media.fromJson(
    Map<String, dynamic> j, {
    MediaState state = MediaState.ready,
  }) {
    final kind = MediaKind.values.byName(j['k'] as String);
    final size = j['size'] as int;
    final w = j['w'] as int? ?? 0, h = j['h'] as int? ?? 0;
    final large = kind == MediaKind.video || kind == MediaKind.file;
    if (size < 1 || size > (large ? maxLargeBytes : maxMediaBytes)) {
      throw const FormatException('bad media size');
    }
    if ((kind == MediaKind.photo || kind == MediaKind.video) &&
        (w < 1 || h < 1 || w > maxPhotoSide || h > maxPhotoSide)) {
      throw const FormatException('bad photo size');
    }
    final still = j['still'] as String?;
    final poster = still == null ? null : base64.decode(still);
    if (poster != null && !isPoster(poster)) {
      throw const FormatException('bad still');
    }
    return Media(
      kind: kind,
      poster: poster,
      name: cleanFileName(j['name'] as String? ?? ''),
      size: size,
      width: w,
      height: h,
      seconds: (j['s'] as int? ?? 0).clamp(
        0,
        kind == MediaKind.video ? 86400 : maxVoiceSeconds,
      ),
      bars: [
        for (final b in (j['bars'] as List? ?? const []).take(voiceBars))
          (b as int).clamp(0, 15),
      ],
      state: state,
    );
  }
}

enum MediaState {
  ready,

  /// Not collected yet. Tried again until it arrives or expires.
  loading,

  /// The pieces expired or were not what the sender described.
  gone,

  /// Large enough that the user decides whether to load it.
  offered,
}

/// Removes paths, control characters and the text direction characters that make
/// `gpj.exe` look like `exe.jpg`.
String cleanFileName(String s) {
  var out = s
      .split(RegExp(r'[/\\]'))
      .last
      .replaceAll(
        RegExp(
          '[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u2069\ufeff:*?"<>|]',
        ),
        '',
      )
      .replaceAll(RegExp(r'^[.\s]+'), '')
      .trim();
  if (out.length > 100) {
    final dot = out.lastIndexOf('.');
    final ext = dot > 0 && out.length - dot <= 12 ? out.substring(dot) : '';
    out = out.substring(0, 100 - ext.length) + ext;
  }
  return out.isEmpty ? 'file' : out;
}

int pieceCount(int size) => (size + pieceBytes - 1) ~/ pieceBytes;

/// One 32 byte hash per piece, joined.
Uint8List hashPieces(Uint8List data) {
  final out = BytesBuilder();
  for (var i = 0; i < pieceCount(data.length); i++) {
    out.add(sha256.convert(pieceOf(data, i)).bytes);
  }
  return out.toBytes();
}

Uint8List pieceOf(Uint8List data, int i) => Uint8List.sublistView(
  data,
  i * pieceBytes,
  min(data.length, (i + 1) * pieceBytes),
);

const _pieceContext = 'burrow piece 1';

/// [key] is random and travels with the message. The mailbox key alone would
/// not hold against a quantum computer.
NostrEvent sealPiece(Uint8List piece, String mailbox, Uint8List key) =>
    wrap(base64.encode(Quantum.seal(key, _pieceContext, piece)), mailbox);

/// Opens [events] and puts every piece that matches [hashes] into [found].
/// Anything else, such as pieces a relay made up, is ignored.
Map<int, Uint8List> openPieces(
  List<NostrEvent> events,
  String mailboxPriv,
  Uint8List key,
  Uint8List hashes,
) {
  final wanted = <String, List<int>>{};
  for (var i = 0; i * 32 < hashes.length; i++) {
    (wanted[toHex(hashes.sublist(i * 32, i * 32 + 32))] ??= []).add(i);
  }
  final found = <int, Uint8List>{};
  for (final e in events) {
    if (wanted.isEmpty) break;
    try {
      final piece = Quantum.open(
        key,
        _pieceContext,
        base64.decode(unwrap(e, mailboxPriv)),
      );
      final at = wanted.remove(toHex(sha256.convert(piece).bytes));
      for (final i in at ?? const <int>[]) {
        found[i] = piece;
      }
    } catch (_) {
      // Damaged or not meant for this mailbox.
    }
  }
  return found;
}

/// Width and height of a JPEG, or null for anything else. Read from the header
/// so that a picture can be rejected before it is decoded.
(int, int)? jpegSize(Uint8List b) {
  if (b.length < 4 || b[0] != 0xff || b[1] != 0xd8) return null;
  var i = 2;
  while (i + 9 < b.length) {
    if (b[i] != 0xff) return null;
    final marker = b[i + 1];
    if (marker == 0xff) {
      i++;
      continue;
    }
    final frame =
        marker >= 0xc0 &&
        marker <= 0xcf &&
        marker != 0xc4 &&
        marker != 0xc8 &&
        marker != 0xcc;
    if (frame) {
      return ((b[i + 7] << 8) | b[i + 8], (b[i + 5] << 8) | b[i + 6]);
    }
    // Picture data starts here, and no size came before it.
    if (marker == 0xda) return null;
    i += 2 + ((b[i + 2] << 8) | b[i + 3]);
  }
  return null;
}
