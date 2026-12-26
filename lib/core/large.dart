import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'media.dart';
import 'nostr.dart';
import 'quantum.dart';
import 'safe.dart';

/// Videos and big files. They are cut into pieces that are stored, sent and
/// received one by one, so that the whole never has to fit in memory and an
/// interrupted transfer goes on where it stopped.
///
/// The message carries only a [LargeKeys.seed] and the hashes of the list of
/// hashes. The contents are pieces 1 and up. The list itself comes before them,
/// as piece 0 and, when it is long, -1 and so on.
const maxLargeBytes = 50 * 1000 * 1000;

/// Some relays refuse envelopes over 32 KB. A full piece stays just below.
const largePiece = 22528;

/// Every so many pieces use a mailbox of their own, because relays limit how
/// much they hand out at once.
const piecesPerBox = 64;

int largeCount(int size) => (size + largePiece - 1) ~/ largePiece;

/// How long content piece [n], counted from 1, is.
int largeLength(int size, int n) =>
    min(largePiece, size - (n - 1) * largePiece);

/// How many pieces the list of hashes takes.
int listCount(int size) =>
    (largeCount(size) * 32 + largePiece - 1) ~/ largePiece;

/// The list cut into pieces: the first is piece 0, the next -1.
List<Uint8List> listParts(Uint8List list) => [
  for (var i = 0; i < list.length; i += largePiece)
    Uint8List.sublistView(list, i, min(list.length, i + largePiece)),
];

/// What the message carries to check the list: one hash for each part.
Uint8List listRoot(Uint8List list) => Uint8List.fromList([
  for (final p in listParts(list)) ...sha256.convert(p).bytes,
]);

/// Everything a transfer needs follows from one random secret, which only ever
/// travels inside a message.
class LargeKeys {
  LargeKeys(this.seed)
    : key = Quantum.hkdf(
        ikm: seed,
        salt: Uint8List(32),
        info: utf8.encode('supi pieces 1'),
        length: 32,
      );

  final Uint8List seed;
  final Uint8List key;
  final _boxes = <int, NostrKey>{};

  /// The mailbox that piece [n] is in.
  NostrKey boxOf(int n) => box(max(0, n) ~/ piecesPerBox);

  NostrKey box(int i) => _boxes[i] ??= NostrKey.fromPrivate(
    toHex(
      Quantum.hkdf(
        ikm: seed,
        salt: Uint8List(32),
        info: utf8.encode('supi box $i'),
        length: 32,
      ),
    ),
  );
}

/// Looks like any other envelope, but skips its elliptic curve step: the key
/// here is stronger than that and known only to the recipients.
NostrEvent _seal(LargeKeys k, int n, Uint8List piece, bool signed) {
  // Rounded up, so that relays do not learn the exact size. The number at the
  // end tells the recipient which piece this is.
  final room = (piece.length + 2047) ~/ 2048 * 2048;
  final padded = Uint8List(room + 4)..setAll(0, piece);
  ByteData.sublistView(padded).setInt32(room, n);
  final content = base64.encode([2, ...Quantum.seal(k.key, _context, padded)]);
  if (signed) return envelope(content, k.boxOf(n).pub);
  // Only relays look at the rest, and signing takes a phone a while.
  return NostrEvent(
    id: '',
    pubkey: '',
    createdAt: 0,
    kind: giftWrapKind,
    tags: const [],
    content: content,
    sig: '',
  );
}

const _context = 'supi piece 1';

/// Null when it is damaged or was made up by a relay.
(int n, Uint8List padded)? _open(LargeKeys k, NostrEvent e) {
  try {
    final sealed = base64.decode(e.content);
    if (sealed[0] != 2) return null;
    final p = Quantum.open(k.key, _context, sealed.sublist(1));
    final room = p.length - 4;
    return (
      ByteData.sublistView(p).getInt32(room),
      Uint8List.sublistView(p, 0, room),
    );
  } catch (_) {
    return null;
  }
}

/// The key of one pen, see safe.dart, for use on another core.
typedef Pen = (Uint8List id, Uint8List key);

/// Prepares pieces for the phone's own storage. Runs on another core.
List<(Uint8List hash, Uint8List stored)> storePieces(
  String msg,
  int first,
  List<Uint8List> pieces,
  Pen pen,
) => [
  for (final (i, p) in pieces.indexed)
    (
      Uint8List.fromList(sha256.convert(p).bytes),
      Safe.sealWith(pen, 'piece $msg ${first + i}', p),
    ),
];

/// Takes pieces out of the phone's storage. Runs on another core.
List<Uint8List> loadPieces(
  String msg,
  int first,
  List<(Uint8List pen, Uint8List stored)> pieces,
) => [
  for (final (i, (pen, stored)) in pieces.indexed)
    Safe.openWith(pen, 'piece $msg ${first + i}', stored),
];

/// From storage into envelopes for relays. Runs on another core.
List<NostrEvent> envelopes(
  String msg,
  int first,
  List<(Uint8List pen, Uint8List stored)> pieces,
  Uint8List seed, {
  bool signed = true,
}) {
  final k = LargeKeys(seed);
  return [
    for (final (i, p) in loadPieces(msg, first, pieces).indexed)
      _seal(k, first + i, p, signed),
  ];
}

/// The list of hashes, if it is among [events] and is the one the sender meant.
Uint8List? findList(
  List<NostrEvent> events,
  Uint8List seed,
  int size,
  Uint8List root,
) {
  final k = LargeKeys(seed);
  final list = Uint8List(largeCount(size) * 32);
  final parts = listParts(list);
  final missing = {for (var i = 0; i < parts.length; i++) i};
  for (final e in events) {
    final opened = _open(k, e);
    if (opened == null || !missing.contains(-opened.$1)) continue;
    final i = -opened.$1;
    if (opened.$2.length < parts[i].length) continue;
    final part = Uint8List.sublistView(opened.$2, 0, parts[i].length);
    final want = Uint8List.sublistView(root, i * 32, (i + 1) * 32);
    if ('${sha256.convert(part)}' != toHex(want)) continue;
    parts[i].setAll(0, part);
    missing.remove(i);
  }
  return missing.isEmpty ? list : null;
}

/// Opens [events] and prepares those pieces in [wanted] for storage that match
/// the list of [hashes]. Runs on another core.
Map<int, Uint8List> takePieces(
  String msg,
  List<NostrEvent> events,
  Set<int> wanted,
  Uint8List seed,
  int size,
  Uint8List hashes,
  Pen pen,
) {
  final k = LargeKeys(seed);
  final out = <int, Uint8List>{};
  for (final e in events) {
    final (n, padded) = _open(k, e) ?? (0, Uint8List(0));
    if (!wanted.contains(n) || out.containsKey(n)) continue;
    final length = largeLength(size, n);
    if (padded.length < length) continue;
    final p = padded.sublist(0, length);
    // Others in a group know the key too, so only the list can be trusted.
    final want = Uint8List.sublistView(hashes, (n - 1) * 32, n * 32);
    if ('${sha256.convert(p)}' != toHex(want)) continue;
    out[n] = Safe.sealWith(pen, 'piece $msg $n', p);
  }
  return out;
}

/// Checks what a message says about a large attachment.
(Uint8List seed, Uint8List root) largeSecrets(
  Map<String, dynamic> j,
  int size,
) {
  final seed = base64.decode(j['seed'] as String);
  final root = base64.decode(j['root'] as String);
  if (seed.length != 32 || root.length != listCount(size) * 32) {
    throw const FormatException('bad media');
  }
  return (seed, root);
}

/// A still from a video, small enough to travel with the message.
const maxPosterBytes = 12000;
const maxPosterSide = 480;

bool isPoster(Uint8List b) {
  final s = jpegSize(b);
  return b.length <= maxPosterBytes &&
      s != null &&
      s.$1 > 0 &&
      s.$2 > 0 &&
      max(s.$1, s.$2) <= maxPosterSide;
}
