part of 'engine.dart';

/// Pieces handled in one go: enough to keep a connection busy, few enough to
/// fit in memory.
const _batch = 12;

/// Larger attachments are loaded only when the user asks for it. Tests use less.
int autoLoadBytes = 10 * 1000 * 1000;

/// Thrown by [LargeMedia.sendLarge] when it was told to stop.
class Cancelled implements Exception {}

/// Videos and big files, see large.dart.
extension LargeMedia on Engine {
  /// Sends [data] with an optional caption. It is stored in small parts, and its
  /// source may be deleted once this completes. [onProgress] gets values from 0
  /// to 1 and returns whether to go on.
  Future<String> sendLarge(
    String chat,
    Media media,
    Stream<List<int>> data, {
    String caption = '',
    String? replyTo,
    bool Function(double)? onProgress,
  }) async {
    final body = caption.trim();
    if (utf8.encode(body).length > Engine.maxTextBytes) {
      throw ArgumentError('caption is too long');
    }
    if (!media.isLarge) throw ArgumentError('wrong size');
    // The same checks the recipient makes.
    Media.fromJson(media.toJson());
    final id = Engine._newId();
    final count = largeCount(media.size);
    final hashes = BytesBuilder(copy: false);
    try {
      var n = 1;
      await for (final part in _cut(data, media.size)) {
        final pen = await _tx(safe.pen);
        final done = await _storeAway(id, n, part, pen);
        await _tx(() {
          for (final (i, (hash, stored)) in done.indexed) {
            db.execute('INSERT INTO pieces VALUES(?,?,?)', [id, n + i, stored]);
            hashes.add(hash);
          }
        });
        n += part.length;
        if (!(onProgress?.call((n - 1) / count) ?? true)) {
          throw Cancelled();
        }
      }
      final list = hashes.takeBytes();
      final seed = randomBytes(32);
      final root = listRoot(list);
      await _tx(() {
        for (final (i, p) in listParts(list).indexed) {
          db.execute('INSERT INTO pieces VALUES(?,?,?)', [
            id,
            -i,
            safe.seal('piece $id ${-i}', p),
          ]);
        }
        _addOutgoing(id, chat, 'media', body, replyTo, {
          ...media.toJson(),
          'seed': base64.encode(seed),
          'root': base64.encode(root),
        });
        db.execute(
          'INSERT INTO media(msg, info, hashes, box, sym, root, state) '
          "VALUES(?,?,?,'',?,?,?)",
          [
            id,
            safe.sealText('info $id', jsonEncode(media.toJson())),
            list,
            safe.seal('sym $id', seed),
            root,
            MediaState.ready.index,
          ],
        );
      });
    } catch (_) {
      if (!_closed) {
        await _tx(() => db.execute('DELETE FROM pieces WHERE msg = ?', [id]));
      }
      rethrow;
    }
    _uploadSoon();
    return id;
  }

  /// Batches of pieces. Throws when there is more or less data than promised.
  static Stream<List<Uint8List>> _cut(Stream<List<int>> data, int size) async* {
    var batch = <Uint8List>[];
    var piece = BytesBuilder();
    var left = size;
    await for (final chunk in data) {
      left -= chunk.length;
      if (left < 0) break;
      for (var at = 0; at < chunk.length;) {
        final to = min(chunk.length, at + largePiece - piece.length);
        piece.add(chunk.sublist(at, to));
        at = to;
        if (piece.length < largePiece) continue;
        batch.add(piece.takeBytes());
        if (batch.length < _batch) continue;
        yield batch;
        batch = [];
      }
    }
    if (left != 0) throw ArgumentError('the file changed');
    if (piece.isNotEmpty) batch.add(piece.takeBytes());
    if (batch.isNotEmpty) yield batch;
  }

  // Apart from everything else, so that the other core gets only what it needs.
  static Future<List<(Uint8List, Uint8List)>> _storeAway(
    String id,
    int first,
    List<Uint8List> part,
    Pen pen,
  ) => Isolate.run(() => storePieces(id, first, part, pen));

  static Future<List<Uint8List>> _loadAway(
    String id,
    int first,
    List<(Uint8List, Uint8List)> part,
  ) => Isolate.run(() => loadPieces(id, first, part));

  static Future<List<NostrEvent>> _envelopesAway(
    String id,
    int first,
    List<(Uint8List, Uint8List)> part,
    Uint8List seed,
  ) => Isolate.run(() => envelopes(id, first, part, seed));

  static Future<Uint8List?> _listAway(
    List<NostrEvent> events,
    Uint8List seed,
    int size,
    Uint8List root,
  ) => Isolate.run(() => findList(events, seed, size, root));

  static Future<Map<int, Uint8List>> _takeAway(
    String id,
    List<NostrEvent> events,
    Set<int> wanted,
    Uint8List seed,
    int size,
    Uint8List hashes,
    Pen pen,
  ) => Isolate.run(
    () => takePieces(id, events, wanted, seed, size, hashes, pen),
  );

  /// Stored pieces with what opens them. Null while locked or if one is gone.
  List<(Uint8List, Uint8List)>? _stored(String msg, int first, int last) {
    final rows = db.select(
      'SELECT data FROM pieces WHERE msg = ? AND n BETWEEN ? AND ? ORDER BY n',
      [msg, first, last],
    );
    if (rows.length != last - first + 1) return null;
    final out = <(Uint8List, Uint8List)>[];
    for (final r in rows) {
      final data = r['data'] as Uint8List;
      final pen = safe.penOf(data);
      if (pen == null) return null;
      out.add((pen, data));
    }
    return out;
  }

  /// Bytes [start] up to but not including [end] of a large attachment, or
  /// fewer. Null when it cannot be read, for example while locked.
  Future<Uint8List?> readLarge(String msg, int start, int end) async {
    final media = _closed ? null : _media(msg);
    if (media == null || media.state != MediaState.ready) return null;
    final stop = min(end, media.size);
    if (start < 0 || start >= stop) return null;
    final first = start ~/ largePiece + 1;
    final last = min(first + _batch - 1, (stop - 1) ~/ largePiece + 1);
    try {
      final stored = _stored(msg, first, last);
      if (stored == null) return null;
      final parts = await _loadAway(msg, first, stored);
      final out = BytesBuilder(copy: false);
      parts.forEach(out.add);
      final base = (first - 1) * largePiece;
      final all = out.takeBytes();
      return Uint8List.sublistView(
        all,
        start - base,
        min(all.length, stop - base),
      );
    } on FormatException {
      return null;
    }
  }

  /// How much of a large attachment has been sent or received, from 0 to 1.
  /// Null when nothing is under way.
  double? progress(String msg) {
    final m = db.select('SELECT state, root FROM media WHERE msg = ?', [
      msg,
    ]).firstOrNull;
    if (m == null || m['root'] == null) return null;
    final media = _media(msg);
    if (media == null) return null;
    final total = largeCount(media.size) + listCount(media.size);
    if (m['state'] == MediaState.loading.index) {
      final n =
          db.select('SELECT count(*) n FROM pieces WHERE msg = ?', [
                msg,
              ]).first['n']
              as int;
      return n / total;
    }
    if (m['state'] != MediaState.ready.index ||
        db.select('SELECT 1 FROM outbox WHERE msg = ? AND due = ?', [
          msg,
          heldDue,
        ]).isEmpty) {
      return null;
    }
    final done =
        db.select('SELECT max(done) n FROM uploads WHERE msg = ?', [
              msg,
            ]).first['n']
            as int?;
    return (done ?? 0) / total;
  }

  /// Loads an attachment that waited for the user's decision.
  Future<void> loadLarge(String msg) async {
    await _tx(
      () => db.execute(
        'UPDATE media SET state = ? WHERE msg = ? AND state = ?',
        [MediaState.loading.index, msg, MediaState.offered.index],
      ),
    );
    _collectSoon();
  }

  void _addIncomingLarge(String msg, Media media, Json j) {
    final (seed, root) = largeSecrets(j, media.size);
    db.execute(
      'INSERT INTO media(msg, info, hashes, box, sym, root, state) '
      "VALUES(?,?,x'','',?,?,?)",
      [
        msg,
        safe.sealText('info $msg', jsonEncode(media.toJson())),
        safe.seal('sym $msg', seed),
        root,
        (media.size > autoLoadBytes ? MediaState.offered : MediaState.loading)
            .index,
      ],
    );
  }

  // --- sending -------------------------------------------------------------

  /// Like [Engine._uploadAll]. Two relays per person are enough for something
  /// this big, or it would eat up the sender's mobile data.
  Future<bool> _uploadLarge() async {
    if (safe.locked) return false;
    final rows = db.select(
      'SELECT DISTINCT o.msg FROM outbox o JOIN contacts c ON c.id = o.contact '
      'JOIN media m ON m.msg = o.msg '
      'WHERE m.root IS NOT NULL AND o.due = ? AND c.send_box IS NOT NULL '
      'ORDER BY o.id',
      [heldDue],
    );
    var left = false;
    for (final r in rows) {
      if (_closed) return false;
      if (!await _uploadOne(r['msg'] as String)) left = true;
    }
    return left;
  }

  int _sentTo(String msg, String relay) =>
      db.select('SELECT done FROM uploads WHERE msg = ? AND relay = ?', [
            msg,
            relay,
          ]).firstOrNull?['done']
          as int? ??
      0;

  Future<bool> _uploadOne(String msg) async {
    final media = _media(msg);
    final m = db.select('SELECT sym FROM media WHERE msg = ?', [
      msg,
    ]).firstOrNull;
    if (m == null || media == null) return true;
    final seed = safe.openBlob('sym $msg', m['sym']);
    if (seed == null) return false;
    // Counted from the first piece of the list, which comes before the contents.
    final lists = listCount(media.size);
    final total = largeCount(media.size) + lists;
    final people = <String, List<String>>{};
    for (final c in db.select(
      'SELECT c.id, c.relays FROM outbox o JOIN contacts c ON c.id = o.contact '
      'WHERE o.msg = ? AND o.due = ? AND c.send_box IS NOT NULL',
      [msg, heldDue],
    )) {
      final urls = (jsonDecode(c['relays'] as String) as List).cast<String>();
      // Those that worked before come first, then those that hold most of it.
      int rank(String u) =>
          (pool.refusal(u) == null ? 0 : 100000) +
          (pool.isConnected(u) ? 0 : 10000) -
          _sentTo(msg, u);
      people[c['id'] as String] =
          (urls.toList()..sort((a, b) => rank(a).compareTo(rank(b))))
              .take(2)
              .toList();
    }
    final done = {
      for (final u in people.values.expand((u) => u)) u: _sentTo(msg, u),
    };
    final released = <String>{};
    Future<void> release() async {
      final ready = [
        for (final p in people.entries)
          if (!released.contains(p.key) &&
              p.value.any((u) => (done[u] ?? 0) >= total))
            p.key,
      ];
      if (ready.isEmpty) return;
      await _tx(() {
        for (final c in ready) {
          db.execute(
            'UPDATE outbox SET due = 1 WHERE msg = ? AND contact = ? AND due = ?',
            [msg, c, heldDue],
          );
        }
      });
      released.addAll(ready);
      _pumpSoon();
    }

    await release();
    // Relays move through the pieces together, so each is sealed only once.
    while (done.values.any((d) => d < total)) {
      final n = done.values.reduce(min);
      final last = min(n + _batch, total) - 1;
      final first = n + 1 - lists;
      final List<(Uint8List, Uint8List)>? stored;
      try {
        stored = _stored(msg, first, last + 1 - lists);
      } on FormatException {
        return true;
      }
      // Locked or deleted meanwhile.
      if (stored == null) return !safe.locked;
      final events = await _envelopesAway(msg, first, stored, seed);
      if (_closed) return false;
      final failed = <String>[];
      await Future.wait([
        for (final url in done.keys)
          () async {
            final ok = await Future.wait([
              for (final (i, e) in events.indexed)
                n + i < done[url]!
                    ? Future.value(true)
                    : pool.publish(
                        [url],
                        e,
                        patience: const Duration(seconds: 45),
                      ),
            ]);
            final stop = ok.indexOf(false);
            if (stop >= 0) failed.add(url);
            done[url] = max(done[url]!, n + (stop < 0 ? events.length : stop));
          }(),
      ]);
      if (_closed) return false;
      _largeUploads.progress();
      final kept = await _tx(() {
        // The message may have been deleted meanwhile.
        if (db.select('SELECT 1 FROM media WHERE msg = ?', [msg]).isEmpty) {
          return false;
        }
        for (final e in done.entries) {
          db.execute('INSERT OR REPLACE INTO uploads VALUES(?,?,?)', [
            msg,
            e.key,
            e.value,
          ]);
        }
        return true;
      });
      if (!kept) return true;
      await release();
      // Tried again later, or not at all if another relay has everything.
      failed.forEach(done.remove);
    }
    return people.keys.every(released.contains);
  }

  // --- receiving -----------------------------------------------------------

  Future<bool> _collectLarge() async {
    if (safe.locked) return false;
    final rows = db.select(
      'SELECT m.msg FROM media m JOIN messages x ON x.id = m.msg '
      'WHERE m.root IS NOT NULL AND m.state = ? ORDER BY m.tries, x.at DESC',
      [MediaState.loading.index],
    );
    var left = false;
    for (final r in rows) {
      if (_closed) return false;
      if (!await _collectOne(r['msg'] as String)) left = true;
    }
    return left;
  }

  Future<bool> _collectOne(String msg) async {
    final media = _media(msg);
    final m = db.select(
      'SELECT m.sym, m.root, m.hashes, x.at FROM media m '
      'JOIN messages x ON x.id = m.msg WHERE m.msg = ?',
      [msg],
    ).firstOrNull;
    if (m == null || media == null) return true;
    final seed = safe.openBlob('sym $msg', m['sym']);
    if (seed == null) return false;
    final keys = LargeKeys(seed);
    final count = largeCount(media.size);
    var hashes = m['hashes'] as Uint8List;
    final wanted = {for (var n = 1; n <= count; n++) n};
    for (final r in db.select('SELECT n FROM pieces WHERE msg = ?', [msg])) {
      wanted.remove(r['n']);
    }
    // Relays that could not be asked for something that is missing.
    var silent = false;
    for (var b = 0; b * piecesPerBox <= count; b++) {
      final here = {
        for (var i = 0; i < piecesPerBox; i++) b * piecesPerBox + i,
      };
      for (final url in _homeRelays) {
        if (hashes.isNotEmpty && !here.any(wanted.contains)) break;
        if (_closed) return false;
        final events = await pool.collect(url, keys.box(b));
        if (_closed) return false;
        if (events == null) {
          silent = true;
          continue;
        }
        if (events.isEmpty) continue;
        if (hashes.isEmpty) {
          final list = await _listAway(
            events,
            seed,
            media.size,
            m['root'] as Uint8List,
          );
          if (list == null) continue;
          hashes = list;
          await _tx(
            () => db.execute('UPDATE media SET hashes = ? WHERE msg = ?', [
              list,
              msg,
            ]),
          );
        }
        final pen = await _tx(safe.pen);
        final got = await _takeAway(
          msg,
          events,
          here.intersection(wanted),
          seed,
          media.size,
          hashes,
          pen,
        );
        if (_closed) return false;
        if (got.isEmpty) continue;
        final kept = await _tx(() {
          if (db.select('SELECT 1 FROM media WHERE msg = ?', [msg]).isEmpty) {
            return false;
          }
          for (final e in got.entries) {
            db.execute('INSERT OR IGNORE INTO pieces VALUES(?,?,?)', [
              msg,
              e.key,
              e.value,
            ]);
          }
          return true;
        });
        if (!kept) return true;
        wanted.removeAll(got.keys);
        _largeCollects.progress();
      }
      // Without the list, no other piece can be checked.
      if (hashes.isEmpty) break;
    }
    final whole = hashes.isNotEmpty && wanted.isEmpty;
    // Relays drop the pieces after a while. Only give up once every relay has
    // answered, since being offline proves nothing.
    final old =
        !silent &&
        Engine._now - (m['at'] as int) > relayRetention.inMilliseconds;
    await _tx(() {
      if (!whole && !old) {
        return db.execute('UPDATE media SET tries = tries + 1 WHERE msg = ?', [
          msg,
        ]);
      }
      // The key has done its work.
      db.execute('UPDATE media SET state = ?, sym = NULL WHERE msg = ?', [
        (whole ? MediaState.ready : MediaState.gone).index,
        msg,
      ]);
      if (!whole) db.execute('DELETE FROM pieces WHERE msg = ?', [msg]);
    });
    return whole || old;
  }
}
