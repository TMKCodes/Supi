import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:audioplayers/audioplayers.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:image_picker/image_picker.dart';
import 'package:record/record.dart';

import '../core/engine.dart';
import '../core/large.dart';
import '../core/media.dart';
import '../core/models.dart';
import '../film.dart';
import '../platform.dart';
import 'common.dart';
import 'film.dart';
import 'theme.dart';

typedef Attachment = (Media, Uint8List);

// --- choosing ----------------------------------------------------------------

/// Draws the picture again at a modest size. The result contains only pixels,
/// so location, camera model and time are left behind.
Future<Attachment> preparePhoto(Uint8List raw) async {
  final image = await _decode(raw);
  final w = image.width, h = image.height;
  final jpg = await _encode(await _pixels(image), w, h, 450000);
  return (
    Media(
      kind: MediaKind.photo,
      name: 'photo.jpg',
      size: jpg.length,
      width: w,
      height: h,
    ),
    jpg,
  );
}

Future<Uint8List> _pixels(ui.Image image) async {
  final pixels = (await image.toByteData())!.buffer.asUint8List();
  image.dispose();
  return pixels;
}

Future<ui.Image> _decode(Uint8List raw) async {
  const side = 1600;
  final buffer = await ui.ImmutableBuffer.fromUint8List(raw);
  final codec = await ui.instantiateImageCodecWithSize(
    buffer,
    // One side only, which keeps the proportions of rotated pictures.
    getTargetSize: (w, h) => max(w, h) <= side
        ? const ui.TargetImageSize()
        : w >= h
        ? const ui.TargetImageSize(width: side)
        : const ui.TargetImageSize(height: side),
  );
  final image = (await codec.getNextFrame()).image;
  codec.dispose();
  return image;
}

Future<Uint8List> _encode(Uint8List rgba, int w, int h, int limit) =>
    Isolate.run(() {
      // JPEG has no transparency, so put clear areas on white.
      for (var i = 0; i < rgba.length; i += 4) {
        final a = rgba[i + 3];
        if (a == 255) continue;
        for (var c = 0; c < 3; c++) {
          rgba[i + c] = min(255, rgba[i + c] + 255 - a);
        }
      }
      final image = img.Image.fromBytes(
        width: w,
        height: h,
        bytes: rgba.buffer,
        bytesOffset: rgba.offsetInBytes,
        numChannels: 4,
      );
      var jpg = Uint8List(0);
      for (final quality in [80, 65, 45, 25, 10]) {
        jpg = img.encodeJpg(image, quality: quality);
        if (jpg.length <= limit) break;
      }
      return jpg;
    });

Future<Uint8List?> _pickPhoto(ImageSource source) async {
  final x = await ImagePicker().pickImage(
    source: source,
    requestFullMetadata: false,
  );
  if (x == null) return null;
  final bytes = await x.readAsBytes();
  await dropCopy(x.path);
  return bytes;
}

/// Something that does not fit into memory, see large.dart.
typedef SendLarge = Future<void> Function(
  Media media,
  Stream<List<int>> data,
  String caption,
);

const _tooLarge = 'That file is too large. The limit is 50 MB.';

/// Asks what to attach and sends it once the user confirms.
Future<void> attach(
  BuildContext context,
  Future<void> Function(Attachment, String caption) send,
  SendLarge sendLarge,
) async {
  final choice = await showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (c) {
      Widget tile(String id, IconData icon, String title, String about) =>
          ListTile(
            leading: Icon(icon),
            title: Text(title),
            subtitle: Text(about),
            onTap: () => Navigator.pop(c, id),
          );
      return SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              tile(
                'photo',
                Icons.photo_outlined,
                'Photo',
                'Location and camera details are removed',
              ),
              if (Film.supported)
                tile(
                  'video',
                  Icons.movie_outlined,
                  'Video',
                  'Made smaller, and location is removed',
                ),
              if (!onDesktop)
                tile(
                  'camera',
                  Icons.photo_camera_outlined,
                  'Camera',
                  'Take a picture now',
                ),
              if (Film.supported)
                tile(
                  'record',
                  Icons.videocam_outlined,
                  'Record a video',
                  'Up to 5 minutes',
                ),
              tile(
                'file',
                Icons.insert_drive_file_outlined,
                'File',
                'Up to 50 MB. Hidden details stay in the file',
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      );
    },
  );
  if (choice == null || !context.mounted) return;
  try {
    switch (choice) {
      case 'file':
        await _attachFile(context, send, sendLarge);
      case 'video' || 'record':
        await _attachVideo(
          context,
          choice == 'record' ? ImageSource.camera : ImageSource.gallery,
          sendLarge,
        );
      default:
        final raw = await _pickPhoto(
          choice == 'camera' ? ImageSource.camera : ImageSource.gallery,
        );
        if (raw == null) return;
        final a = await preparePhoto(raw);
        if (!context.mounted) return;
        final caption = await push<String>(
          context,
          PreviewPage(a.$1, bytes: a.$2),
        );
        if (caption != null) await send(a, caption);
    }
  } on FilmProblem catch (e) {
    if (context.mounted) toast(context, e.text);
  } catch (e) {
    if (context.mounted) _explain(context, e);
  }
}

Future<void> _attachFile(
  BuildContext context,
  Future<void> Function(Attachment, String caption) send,
  SendLarge sendLarge,
) async {
  final f = await FilePicker.pickFile();
  if (f == null) return;
  try {
    final size = await f.length();
    if (size != null && size > maxLargeBytes) {
      throw const FilmProblem(_tooLarge);
    }
    final name = cleanFileName(f.name);
    final large = size != null && size > maxMediaBytes;
    final bytes = large ? null : await f.readAsBytes();
    if (bytes != null && bytes.isEmpty) {
      throw const FilmProblem('That file is empty.');
    }
    // Some sources do not say how large something is.
    if (bytes != null && bytes.length > maxLargeBytes) {
      throw const FilmProblem(_tooLarge);
    }
    final media = Media(
      kind: MediaKind.file,
      name: name,
      size: bytes?.length ?? size!,
    );
    if (!context.mounted) return;
    final caption = await push<String>(context, PreviewPage(media));
    if (caption == null) return;
    media.isLarge
        ? await sendLarge(
            media,
            bytes == null ? f.readAsByteStream() : Stream.value(bytes),
            caption,
          )
        : await send((media, bytes!), caption);
  } finally {
    if (!onDesktop) {
      await FilePicker.clearTemporaryFiles().catchError((_) {});
    }
  }
}

Future<void> _attachVideo(
  BuildContext context,
  ImageSource source,
  SendLarge sendLarge,
) async {
  final x = await ImagePicker().pickVideo(
    source: source,
    maxDuration: source == ImageSource.camera
        ? const Duration(minutes: 5)
        : null,
  );
  if (x == null) return;
  (Media, File)? made;
  try {
    if (!context.mounted) return;
    made = await withProgress(context, 'Making the video smaller', (report, _) {
      Film.onProgress = (p) => report(p / 100);
      return Film.prepare(x.path);
    }, onStop: Film.stop);
    if (made == null || !context.mounted) return;
    final (media, file) = made;
    final caption = await push<String>(context, PreviewPage(media, film: file));
    if (caption != null) await sendLarge(media, file.openRead(), caption);
  } on PlatformException catch (e) {
    throw FilmProblem(switch (e.code) {
      'long' => 'That video is too long. About 15 minutes fit.',
      _ => 'That video could not be read. Try another one.',
    });
  } finally {
    Film.onProgress = null;
    // Both are unencrypted copies in the app's cache.
    await dropCopy(x.path);
    if (made != null) await dropCopy(made.$2.path);
  }
}

void _explain(BuildContext context, Object e) => toast(
  context,
  e is PlatformException && e.code.contains('denied')
      ? 'Allow camera access for Supi in your $device settings.'
      : 'That could not be opened. Try another one.',
);

// --- profile picture ---------------------------------------------------------

Future<void> changePicture(BuildContext context, Engine engine) async {
  final choice = await showModalBottomSheet<String>(
    context: context,
    builder: (c) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.photo_outlined),
            title: const Text('Choose a photo'),
            onTap: () => Navigator.pop(c, 'photo'),
          ),
          if (!onDesktop)
            ListTile(
              leading: const Icon(Icons.photo_camera_outlined),
              title: const Text('Take a picture'),
              onTap: () => Navigator.pop(c, 'camera'),
            ),
          if (engine.picture(engine.me) != null)
            ListTile(
              iconColor: c.colors.error,
              textColor: c.colors.error,
              leading: const Icon(Icons.delete_outline),
              title: const Text('Remove picture'),
              onTap: () => Navigator.pop(c, 'remove'),
            ),
          const SizedBox(height: 8),
        ],
      ),
    ),
  );
  if (choice == null) return;
  try {
    if (choice == 'remove') return await engine.setPicture(null);
    final raw = await _pickPhoto(
      choice == 'camera' ? ImageSource.camera : ImageSource.gallery,
    );
    if (raw == null) return;
    final image = await _decode(raw);
    if (!context.mounted) return image.dispose();
    final jpg = await push<Uint8List>(context, CropPage(image));
    if (jpg != null) await engine.setPicture(jpg);
  } catch (e) {
    if (context.mounted) _explain(context, e);
  }
}

/// Draws the [part] of [image] that was chosen as a small square JPEG.
Future<Uint8List> cropPicture(ui.Image image, Rect part) async {
  const side = pictureSide;
  final recorder = ui.PictureRecorder();
  Canvas(recorder).drawImageRect(
    image,
    part,
    Rect.fromLTWH(0, 0, side.toDouble(), side.toDouble()),
    Paint()..filterQuality = FilterQuality.medium,
  );
  final drawing = recorder.endRecording();
  final small = await drawing.toImage(side, side);
  drawing.dispose();
  return _encode(await _pixels(small), side, side, maxPictureBytes);
}

/// Move and zoom the photo under a round window. Pops with the picture.
class CropPage extends StatefulWidget {
  const CropPage(this.image, {super.key});

  final ui.Image image;

  @override
  State<CropPage> createState() => _CropPageState();
}

class _CropPageState extends State<CropPage> {
  TransformationController? view;
  bool busy = false;

  @override
  void dispose() {
    view?.dispose();
    widget.image.dispose();
    super.dispose();
  }

  Future<void> _use(double window, double scale) async {
    setState(() => busy = true);
    final a = view!.toScene(Offset.zero) / scale;
    final b = view!.toScene(Offset(window, window)) / scale;
    final jpg = await cropPicture(widget.image, Rect.fromPoints(a, b));
    if (mounted) Navigator.pop(context, jpg);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Profile picture')),
    body: SafeArea(
      child: LayoutBuilder(
        builder: (context, box) {
          final w = widget.image.width, h = widget.image.height;
          final window = min(box.maxWidth - 40, box.maxHeight - 170);
          // At rest the photo just covers the window, starting centred.
          final scale = window / min(w, h);
          final size = Size(w * scale, h * scale);
          view ??= TransformationController(
            Matrix4.translationValues(
              (window - size.width) / 2,
              (window - size.height) / 2,
              0,
            ),
          );
          return Column(
            children: [
              const Spacer(),
              ClipOval(
                child: SizedBox.square(
                  dimension: window,
                  child: InteractiveViewer(
                    transformationController: view,
                    constrained: false,
                    minScale: 1,
                    maxScale: 5,
                    child: SizedBox.fromSize(
                      size: size,
                      child: RawImage(image: widget.image, fit: BoxFit.fill),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'Drag to move, pinch to zoom',
                style: context.type.bodySmall,
              ),
              const Spacer(),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: busy ? null : () => _use(window, scale),
                    child: const Text('Use picture'),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    ),
  );
}

/// A last look before sending. Pops with the caption.
class PreviewPage extends StatefulWidget {
  const PreviewPage(this.media, {super.key, this.bytes, this.film});

  final Media media;

  /// Of a photo.
  final Uint8List? bytes;
  final File? film;

  @override
  State<PreviewPage> createState() => _PreviewPageState();
}

class _PreviewPageState extends State<PreviewPage> {
  final caption = TextEditingController();

  @override
  void dispose() {
    caption.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = widget.media;
    final photo = media.kind == MediaKind.photo;
    return Scaffold(
      appBar: AppBar(
        title: Text(switch (media.kind) {
          MediaKind.photo => 'Send photo',
          MediaKind.video => 'Send video, ${fileSize(media.size)}',
          _ => 'Send file',
        }),
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: photo
                      ? ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: Image.memory(
                            widget.bytes!,
                            semanticLabel: 'The photo you are about to send',
                          ),
                        )
                      : widget.film != null
                      ? ClipRRect(
                          borderRadius: BorderRadius.circular(12),
                          child: ColoredBox(
                            color: Colors.black,
                            child: FilmView.file(widget.film!),
                          ),
                        )
                      : _FileLine(media, context.colors.onSurface),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 8, 10),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: caption,
                      minLines: 1,
                      maxLines: 4,
                      maxLength: 1000,
                      enableIMEPersonalizedLearning: false,
                      textCapitalization: TextCapitalization.sentences,
                      style: context.type.bodyLarge,
                      decoration: const InputDecoration(
                        hintText: 'Add a caption',
                        counterText: '',
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 13,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton.filled(
                    tooltip: 'Send',
                    constraints: const BoxConstraints.tightFor(
                      width: 48,
                      height: 48,
                    ),
                    onPressed: () => Navigator.pop(context, caption.text),
                    icon: const Icon(Icons.arrow_upward),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Lets the user choose where an unencrypted copy goes.
Future<void> saveAttachment(BuildContext context, Message m) async {
  final engine = EngineScope.of(context);
  final media = m.media!;
  final type = switch (media.kind) {
    MediaKind.photo => 'image/jpeg',
    MediaKind.voice => 'audio/aac',
    MediaKind.video => 'video/mp4',
    MediaKind.file => 'application/octet-stream',
  };
  try {
    final Uri? at;
    if (media.isLarge && FilePicker.supportsSaveFileFromStream) {
      at = await FilePicker.saveFileFromStream(
        fileName: media.name,
        data: readAll(engine, m.id, 0, media.size),
        mimeType: type,
      );
    } else {
      final bytes = media.isLarge
          ? await readAll(engine, m.id, 0, media.size)
                .fold(BytesBuilder(copy: false), (b, part) => b..add(part))
                .then((b) => b.takeBytes())
          : engine.mediaBytes(m.id);
      if (bytes == null) return;
      at = await FilePicker.saveFile(
        fileName: media.name,
        bytes: bytes,
        mimeType: type,
      );
    }
    if (at != null && context.mounted) toast(context, 'Saved');
  } catch (_) {
    if (context.mounted) toast(context, 'That could not be saved.');
  }
}

// --- recording ---------------------------------------------------------------

/// Records into memory. Nothing is written to the phone's storage.
class VoiceNote extends ChangeNotifier {
  AudioRecorder? _recorder;
  final _sound = BytesBuilder(copy: false);
  final _loudness = <double>[];
  final _watch = Stopwatch();
  final _subs = <StreamSubscription<void>>[];
  Completer<void>? _drained;

  /// Null when idle. False once recording has stopped but nothing is sent yet.
  bool? recording;

  int get seconds => min(maxVoiceSeconds, _watch.elapsed.inSeconds);
  double get level => _loudness.isEmpty ? 0 : _loudness.last;

  /// Returns false when the microphone may not be used.
  Future<bool> start() async {
    final r = _recorder = AudioRecorder();
    if (!await r.hasPermission()) {
      await cancel();
      return false;
    }
    final drained = _drained = Completer<void>();
    final stream = await r.startStream(
      RecordConfig(
        // AAC in ADTS form, which plays without a file header. Linux can only
        // record plain sound into memory.
        encoder: onLinux ? AudioEncoder.pcm16bits : AudioEncoder.aacLc,
        sampleRate: 24000,
        bitRate: 32000,
        numChannels: 1,
        noiseSuppress: true,
      ),
    );
    _watch.start();
    recording = true;
    _subs
      ..add(
        (onLinux ? await _encoded(stream) : stream).listen(
          _sound.add,
          onDone: () => drained.isCompleted ? null : drained.complete(),
          onError: (_) => drained.isCompleted ? null : drained.complete(),
        ),
      )
      ..add(
        r.onAmplitudeChanged(const Duration(milliseconds: 100)).listen((a) {
          _loudness.add(((a.current + 45) / 45).clamp(0, 1));
          if (seconds >= maxVoiceSeconds ||
              _sound.length > maxMediaBytes - 65536) {
            unawaited(stop());
          }
          notifyListeners();
        }),
      );
    notifyListeners();
    return true;
  }

  /// Turns plain sound into AAC with a program that Linux systems have, without
  /// a file in between.
  Future<Stream<List<int>>> _encoded(Stream<Uint8List> plain) async {
    final p = await Process.start('ffmpeg', const [
      ...['-loglevel', 'quiet', '-f', 's16le', '-ar', '24000', '-ac', '1'],
      ...['-i', '-', '-c:a', 'aac', '-b:a', '32k', '-f', 'adts', '-'],
    ]);
    unawaited(p.stderr.drain<void>().catchError((Object _) {}));
    unawaited(
      p.stdin
          .addStream(plain)
          .then((_) => p.stdin.close())
          .catchError((Object _) => p.kill()),
    );
    return p.stdout;
  }

  /// Also called when the app leaves the screen. What was said is kept until
  /// the user sends or discards it.
  Future<void> stop() async {
    if (recording != true) return;
    recording = false;
    _watch.stop();
    await _recorder!.stop();
    await _drained!.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () {},
    );
    if (recording == false) notifyListeners();
  }

  Future<Attachment?> finish() async {
    await stop();
    final bytes = _sound.takeBytes();
    final length = max(1, seconds);
    final bars = _bars(_loudness);
    final tooShort = _watch.elapsedMilliseconds < 500 || bytes.isEmpty;
    await cancel();
    if (tooShort) return null;
    return (
      Media(
        kind: MediaKind.voice,
        name: 'voice.aac',
        size: bytes.length,
        seconds: length,
        bars: bars,
      ),
      bytes,
    );
  }

  Future<void> cancel() async {
    recording = null;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _sound.clear();
    _loudness.clear();
    _watch
      ..stop()
      ..reset();
    final r = _recorder;
    _recorder = null;
    if (hasListeners) notifyListeners();
    await r?.dispose();
  }

  static List<int> _bars(List<double> levels) {
    if (levels.isEmpty) return const [];
    return [
      for (var i = 0; i < voiceBars; i++)
        (levels
                    .sublist(
                      i * levels.length ~/ voiceBars,
                      max(
                        i * levels.length ~/ voiceBars + 1,
                        (i + 1) * levels.length ~/ voiceBars,
                      ),
                    )
                    .reduce(max) *
                15)
            .round(),
    ];
  }
}

String minutes(int s) => '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';

/// Replaces the text field while a voice message is being made.
class RecordingBar extends StatelessWidget {
  const RecordingBar(this.note, {super.key, required this.onSend});

  final VoiceNote note;
  final VoidCallback onSend;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      IconButton(
        tooltip: 'Discard recording',
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        onPressed: note.cancel,
        icon: const Icon(Icons.delete_outline),
      ),
      const SizedBox(width: 8),
      Container(
        width: 12 + 14 * note.level,
        height: 12 + 14 * note.level,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: note.recording == true
              ? context.colors.error
              : context.hues.quiet,
        ),
      ),
      SizedBox(width: 12 + 14 * (1 - note.level)),
      Text(minutes(note.seconds), style: context.type.titleMedium),
      const SizedBox(width: 12),
      Expanded(
        child: Text(
          note.recording == true ? 'Recording' : 'Ready to send',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: context.type.bodySmall,
        ),
      ),
      if (note.recording == true)
        IconButton(
          tooltip: 'Stop recording',
          constraints: const BoxConstraints.tightFor(width: 48, height: 48),
          onPressed: note.stop,
          icon: const Icon(Icons.stop_circle_outlined),
        ),
      IconButton.filled(
        tooltip: 'Send voice message',
        constraints: const BoxConstraints.tightFor(width: 48, height: 48),
        onPressed: onSend,
        icon: const Icon(Icons.arrow_upward),
      ),
    ],
  );
}

// --- playing -----------------------------------------------------------------

/// Plays one voice message at a time.
class VoicePlayer extends ChangeNotifier {
  VoicePlayer._();
  static final instance = VoicePlayer._();

  AudioPlayer? _player;
  FilmServer? _server;
  final _subs = <StreamSubscription<void>>[];
  String? message;
  bool playing = false;
  Duration position = Duration.zero;

  Future<void> toggle(String id, Uint8List? bytes) async {
    if (message == id && _player != null) {
      playing = !playing;
      notifyListeners();
      return playing ? _player!.resume() : _player!.pause();
    }
    await stop();
    if (bytes == null) return;
    final p = _player = AudioPlayer();
    message = id;
    playing = true;
    position = Duration.zero;
    _subs
      ..add(
        p.onPositionChanged.listen((t) {
          position = t;
          notifyListeners();
        }),
      )
      ..add(p.onPlayerComplete.listen((_) => stop()));
    notifyListeners();
    try {
      // Elsewhere the library would leave an unencrypted copy in a file.
      if (onLinux || Platform.isMacOS || Platform.isIOS) {
        final s = await FilmServer.sound(bytes);
        if (_player != p) return await s.close();
        _server = s;
        return await p.play(UrlSource('${s.address}', mimeType: 'audio/aac'));
      }
      await p.play(BytesSource(bytes, mimeType: 'audio/aac'));
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  Future<void> stop() async {
    final p = _player;
    if (p == null) return;
    _player = null;
    message = null;
    playing = false;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    final s = _server;
    _server = null;
    notifyListeners();
    await p.dispose();
    await s?.close();
  }
}

// --- inside a bubble ---------------------------------------------------------

String fileSize(int bytes) => bytes < 1000
    ? '$bytes bytes'
    : bytes < 1000000
    ? '${(bytes / 1000).round()} KB'
    : '${(bytes / 1000000).toStringAsFixed(1)} MB';

class MediaView extends StatelessWidget {
  const MediaView(this.message, this.engine, {super.key, required this.color});

  final Message message;
  final Engine engine;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final media = message.media!;
    if (media.state == MediaState.gone) {
      return Text(
        'This attachment is no longer available',
        style: context.type.bodyMedium!.copyWith(
          color: color.withValues(alpha: 0.78),
        ),
      );
    }
    return switch (media.kind) {
      MediaKind.photo => _Photo(message, engine, color),
      MediaKind.voice => _Voice(message, engine, color),
      MediaKind.video => VideoBubble(message, engine, color),
      MediaKind.file => InkWell(
        onTap: switch (media.state) {
          MediaState.ready => () => saveAttachment(context, message),
          MediaState.offered => () => engine.loadLarge(message.id),
          _ => null,
        },
        child: _FileLine(media, color, part: engine.progress(message.id)),
      ),
    };
  }
}

class _FileLine extends StatelessWidget {
  const _FileLine(this.media, this.color, {this.part});

  final Media media;
  final Color color;

  /// How much has been sent or loaded.
  final double? part;

  String get _about {
    final size = fileSize(media.size);
    final p = part == null ? '' : ' ${(part! * 100).floor()} %';
    return switch (media.state) {
      MediaState.loading => '$size, loading$p',
      MediaState.offered => '$size, tap to load',
      _ => part == null ? size : '$size, sending$p',
    };
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.insert_drive_file_outlined, size: 30, color: color),
        const SizedBox(width: 10),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                media.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: context.type.titleSmall!.copyWith(color: color),
              ),
              Text(
                _about,
                style: context.type.labelSmall!.copyWith(
                  color: color.withValues(alpha: 0.78),
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

class _Photo extends StatefulWidget {
  const _Photo(this.message, this.engine, this.color);

  final Message message;
  final Engine engine;
  final Color color;

  @override
  State<_Photo> createState() => _PhotoState();
}

class _PhotoState extends State<_Photo> {
  // Kept so that the picture is not read again on every change in the chat.
  late Uint8List? bytes = widget.engine.mediaBytes(widget.message.id);

  @override
  void didUpdateWidget(_Photo old) {
    super.didUpdateWidget(old);
    bytes ??= widget.engine.mediaBytes(widget.message.id);
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.message.media!;
    final shape = (m.width / m.height).clamp(0.6, 1.9);
    final width = min(260.0, 320 * shape);
    final data = bytes;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: SizedBox(
          width: width,
          child: AspectRatio(
            aspectRatio: shape,
            child: data == null
                ? ColoredBox(
                    color: widget.color.withValues(alpha: 0.08),
                    child: Center(
                      child: Text(
                        'Loading photo',
                        style: context.type.labelSmall!.copyWith(
                          color: widget.color,
                        ),
                      ),
                    ),
                  )
                : GestureDetector(
                    onTap: () => push(context, PhotoPage(data)),
                    child: Image.memory(
                      data,
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      semanticLabel: 'Photo',
                      cacheWidth:
                          (width * MediaQuery.devicePixelRatioOf(context))
                              .round(),
                      errorBuilder: (_, _, _) =>
                          const Center(child: Text('Cannot show this photo')),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

class PhotoPage extends StatelessWidget {
  const PhotoPage(this.bytes, {super.key});

  final Uint8List bytes;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    appBar: AppBar(
      backgroundColor: Colors.black,
      foregroundColor: Colors.white,
    ),
    body: SizedBox.expand(
      child: InteractiveViewer(
        maxScale: 5,
        child: Image.memory(bytes, semanticLabel: 'Photo'),
      ),
    ),
  );
}

class _Voice extends StatelessWidget {
  const _Voice(this.message, this.engine, this.color);

  final Message message;
  final Engine engine;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final media = message.media!;
    final player = VoicePlayer.instance;
    return ListenableBuilder(
      listenable: player,
      builder: (context, _) {
        final mine = player.message == message.id;
        final at = mine ? player.position : Duration.zero;
        final part = media.seconds == 0
            ? 0.0
            : (at.inMilliseconds / 1000 / media.seconds).clamp(0.0, 1.0);
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              tooltip: mine && player.playing
                  ? 'Pause voice message'
                  : 'Play voice message',
              color: color,
              constraints: const BoxConstraints.tightFor(width: 48, height: 48),
              padding: EdgeInsets.zero,
              onPressed: media.state != MediaState.ready
                  ? null
                  : () async {
                      try {
                        await player.toggle(
                          message.id,
                          mine ? null : engine.mediaBytes(message.id),
                        );
                      } catch (_) {
                        if (context.mounted) {
                          toast(context, 'That could not be played.');
                        }
                      }
                    },
              icon: Icon(
                mine && player.playing ? Icons.pause : Icons.play_arrow,
                size: 32,
              ),
            ),
            Flexible(
              child: CustomPaint(
                size: const Size(140, 30),
                painter: _Bars(media.bars, part, color),
              ),
            ),
            const SizedBox(width: 10),
            Text(
              media.state == MediaState.loading
                  ? 'Loading'
                  : minutes(mine ? at.inSeconds : media.seconds),
              style: context.type.labelMedium!.copyWith(color: color),
            ),
          ],
        );
      },
    );
  }
}

/// The shape of what was said, filling in as it plays.
class _Bars extends CustomPainter {
  _Bars(this.bars, this.part, this.color);

  final List<int> bars;
  final double part;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final n = max(1, bars.length);
    final step = size.width / n;
    for (var i = 0; i < n; i++) {
      final v = bars.isEmpty ? 0 : bars[i];
      final h = 3 + v / 15 * (size.height - 3);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset((i + 0.5) * step, size.height / 2),
            width: max(1, step * 0.6),
            height: h,
          ),
          const Radius.circular(2),
        ),
        Paint()..color = i / n < part ? color : color.withValues(alpha: 0.4),
      );
    }
  }

  @override
  bool shouldRepaint(_Bars o) =>
      o.part != part || o.color != color || o.bars != bars;
}
