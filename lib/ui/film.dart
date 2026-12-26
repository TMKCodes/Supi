import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../core/engine.dart';
import '../core/media.dart';
import '../core/models.dart';
import '../film.dart';
import '../lock.dart';
import '../platform.dart';
import 'common.dart';
import 'media.dart';
import 'theme.dart';

/// Shows how far [work] is, with a way out. Null when the user stopped it.
Future<T?> withProgress<T>(
  BuildContext context,
  String title,
  Future<T> Function(void Function(double) report, bool Function() stopped)
  work, {
  VoidCallback? onStop,
}) async {
  final part = ValueNotifier<double?>(null);
  var stopped = false, over = false;
  final navigator = Navigator.of(context, rootNavigator: true);
  final shown = showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (c) => PopScope(
      canPop: false,
      child: AlertDialog(
        title: Text(title),
        content: ValueListenableBuilder(
          valueListenable: part,
          builder: (_, v, _) => LinearProgressIndicator(value: v),
        ),
        actions: [
          TextButton(
            onPressed: () {
              stopped = true;
              onStop?.call();
            },
            child: const Text('Stop'),
          ),
        ],
      ),
    ),
  ).whenComplete(() => over = true);
  try {
    return await work((v) => over ? null : part.value = v, () => stopped);
  } catch (_) {
    if (stopped) return null;
    rethrow;
  } finally {
    // Locking the app throws the dialog away by itself.
    if (!over && navigator.mounted) navigator.pop();
    unawaited(shown.whenComplete(part.dispose));
  }
}

/// A video in a chat: a still until it is opened.
class VideoBubble extends StatelessWidget {
  const VideoBubble(this.message, this.engine, this.color, {super.key});

  final Message message;
  final Engine engine;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final m = message.media!;
    final part = engine.progress(message.id);
    final shape = (m.width / m.height).clamp(0.6, 1.9);
    final offered = m.state == MediaState.offered;
    final ready = m.state == MediaState.ready;
    final done = part == null ? null : '${(part * 100).floor()} %';
    final label = ready
        ? done == null
              ? minutes(m.seconds)
              : 'Sending, $done'
        : offered
        ? '${minutes(m.seconds)}, ${fileSize(m.size)}'
        : 'Loading, ${done ?? '0 %'}';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Semantics(
        button: true,
        label: offered ? 'Load video, $label' : 'Video, $label',
        excludeSemantics: true,
        child: GestureDetector(
          onTap: ready
              ? () => push(context, FilmPage(message, engine))
              : offered
              ? () => engine.loadLarge(message.id)
              : null,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: shape < 1 ? 320 * shape : 260,
              child: AspectRatio(
                aspectRatio: shape.toDouble(),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (m.poster == null)
                      const ColoredBox(color: Color(0xff2b2230))
                    else
                      Image.memory(
                        m.poster!,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) =>
                            const ColoredBox(color: Color(0xff2b2230)),
                      ),
                    Center(
                      child: Container(
                        width: 56,
                        height: 56,
                        decoration: const BoxDecoration(
                          color: Color(0xb3000000),
                          shape: BoxShape.circle,
                        ),
                        child: ready || offered
                            ? Icon(
                                ready ? Icons.play_arrow : Icons.arrow_downward,
                                color: Colors.white,
                                size: 32,
                              )
                            : Padding(
                                padding: const EdgeInsets.all(14),
                                child: CircularProgressIndicator(
                                  value: part ?? 0,
                                  strokeWidth: 3,
                                  color: Colors.white,
                                  backgroundColor: Colors.white24,
                                ),
                              ),
                      ),
                    ),
                    Positioned(
                      left: 8,
                      bottom: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xb3000000),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          label,
                          style: context.type.labelSmall!.copyWith(
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Plays a video from a chat over the whole screen.
class FilmPage extends StatefulWidget {
  const FilmPage(this.message, this.engine, {super.key});

  final Message message;
  final Engine engine;

  @override
  State<FilmPage> createState() => _FilmPageState();
}

class _FilmPageState extends State<FilmPage> {
  FilmServer? server;

  Future<VideoPlayerController> _open() async {
    final s = await FilmServer.open(
      widget.engine,
      widget.message.id,
      widget.message.media!.size,
    );
    if (!mounted) {
      await s.close();
      throw StateError('closed');
    }
    server = s;
    return VideoPlayerController.networkUrl(s.address);
  }

  @override
  void dispose() {
    unawaited(server?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: Colors.black,
    appBar: AppBar(
      backgroundColor: Colors.black,
      foregroundColor: Colors.white,
      actions: [
        IconButton(
          tooltip: 'Save to $device',
          onPressed: () => saveAttachment(context, widget.message),
          icon: const Icon(Icons.download_outlined),
        ),
      ],
    ),
    body: SafeArea(child: FilmView(_open)),
  );
}

/// A player with its controls.
class FilmView extends StatefulWidget {
  const FilmView(this.open, {super.key, this.autoplay = true});

  FilmView.file(File file, {Key? key})
    : this(
        () async => VideoPlayerController.file(file),
        key: key,
        autoplay: false,
      );

  final Future<VideoPlayerController> Function() open;
  final bool autoplay;

  @override
  State<FilmView> createState() => _FilmViewState();
}

class _FilmViewState extends State<FilmView> {
  VideoPlayerController? film;
  bool failed = false;

  @override
  void initState() {
    super.initState();
    unawaited(VoicePlayer.instance.stop());
    unawaited(_start());
  }

  Future<void> _start() async {
    VideoPlayerController? f;
    try {
      if (!Film.plays) throw UnsupportedError('no player');
      f = await widget.open();
      if (!mounted) return await f.dispose();
      film = f..addListener(_changed);
      await f.initialize();
      if (mounted && widget.autoplay) await f.play();
    } catch (_) {
      if (mounted) setState(() => failed = true);
    }
  }

  void _changed() {
    if (!mounted) return;
    // Watching counts as being there.
    if (film!.value.isPlaying) lock.active();
    setState(() => failed |= film!.value.hasError);
  }

  @override
  void dispose() {
    unawaited(film?.dispose());
    super.dispose();
  }

  Future<void> _toggle() async {
    final f = film!;
    if (f.value.isPlaying) return f.pause();
    if (f.value.position >= f.value.duration) await f.seekTo(Duration.zero);
    await f.play();
  }

  @override
  Widget build(BuildContext context) {
    const white = Colors.white;
    if (failed) {
      return Center(
        child: Text(
          Film.plays
              ? 'This video cannot be played.'
              : 'Supi cannot play videos on Linux yet. Save it to watch it.',
          textAlign: TextAlign.center,
          style: context.type.bodyLarge!.copyWith(color: white),
        ),
      );
    }
    final v = film?.value;
    if (v == null || !v.isInitialized) {
      return const Center(child: CircularProgressIndicator(color: white));
    }
    final length = v.duration.inMilliseconds.toDouble();
    return Column(
      children: [
        Expanded(
          child: GestureDetector(
            onTap: _toggle,
            child: Center(
              child: AspectRatio(
                aspectRatio: v.aspectRatio,
                child: VideoPlayer(film!),
              ),
            ),
          ),
        ),
        Row(
          children: [
            IconButton(
              tooltip: v.isPlaying ? 'Pause' : 'Play',
              color: white,
              iconSize: 32,
              constraints: const BoxConstraints.tightFor(width: 56, height: 56),
              onPressed: _toggle,
              icon: Icon(v.isPlaying ? Icons.pause : Icons.play_arrow),
            ),
            Text(
              minutes(v.position.inSeconds),
              style: context.type.labelMedium!.copyWith(color: white),
            ),
            Expanded(
              child: Slider(
                activeColor: white,
                inactiveColor: Colors.white30,
                semanticFormatterCallback: (x) => minutes(x ~/ 1000),
                max: length < 1 ? 1 : length,
                value: v.position.inMilliseconds.toDouble().clamp(
                  0,
                  length < 1 ? 1 : length,
                ),
                onChanged: (x) =>
                    film!.seekTo(Duration(milliseconds: x.round())),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 20),
              child: Text(
                minutes(v.duration.inSeconds),
                style: context.type.labelMedium!.copyWith(color: white),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
