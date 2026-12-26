import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';

import '../lock.dart';
import '../scan.dart';
import 'theme.dart';

/// Shows the camera and reports the QR codes it sees. Pictures are read in
/// memory on this phone and never stored.
class Scanner extends StatefulWidget {
  const Scanner(this.onCode, {super.key});

  final ValueChanged<String> onCode;

  @override
  State<Scanner> createState() => _ScannerState();
}

class _ScannerState extends State<Scanner> with WidgetsBindingObserver {
  CameraController? camera;
  bool failed = false;
  bool reading = false;
  bool hidden = false;

  /// Whether nobody is looking at the camera picture.
  bool away = false;

  /// Goes up on every start and stop, so a slow start can tell it is outdated.
  int run = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    lock.addListener(_follow);
    unawaited(_start());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    lock.removeListener(_follow);
    _stop();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Not on "inactive": the question for camera access causes that too.
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused) {
      hidden = true;
    } else if (state == AppLifecycleState.resumed) {
      hidden = false;
    }
    _follow();
  }

  void _follow() {
    if (away == (hidden || lock.closed)) return;
    away = !away;
    away ? setState(_stop) : unawaited(_start());
  }

  void _stop() {
    run++;
    final old = camera;
    camera = null;
    old?.dispose().ignore();
  }

  Future<void> _start() async {
    final mine = ++run;
    CameraController? c;
    try {
      final all = await availableCameras();
      if (!mounted || mine != run) return;
      c = CameraController(
        all.firstWhere(
          (d) => d.lensDirection == CameraLensDirection.back,
          orElse: () => all.first,
        ),
        // Invites are dense codes, so small details count.
        ResolutionPreset.veryHigh,
        enableAudio: false,
        // Its first plane is the greyscale picture.
        imageFormatGroup: ImageFormatGroup.yuv420,
      );
      await c.initialize();
      if (mounted && mine == run) await c.startImageStream(_look);
      if (!mounted || mine != run) return c.dispose().ignore();
      setState(() {
        camera = c;
        failed = false;
      });
    } catch (_) {
      c?.dispose().ignore();
      if (mounted && mine == run) setState(() => failed = true);
    }
  }

  Future<void> _look(CameraImage image) async {
    if (reading || !mounted || away) return;
    reading = true;
    try {
      final grey = image.planes.first;
      final text = await _read(
        grey.bytes,
        image.width,
        image.height,
        grey.bytesPerRow,
      );
      if (text != null && mounted && !away) widget.onCode(text);
      // Several tries a second are plenty, and the phone stays cool.
      await Future<void>.delayed(const Duration(milliseconds: 150));
    } finally {
      reading = false;
    }
  }

  // Static, so that only the picture is copied to the other isolate.
  static Future<String?> _read(Uint8List grey, int w, int h, int stride) =>
      Isolate.run(() => readQr(grey, w, h, stride));

  @override
  Widget build(BuildContext context) {
    if (failed) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'The camera is not available. Allow it in your phone '
            'settings, or paste the invite below.',
            textAlign: TextAlign.center,
            style: context.type.bodyMedium!.copyWith(color: Colors.white),
          ),
        ),
      );
    }
    final c = camera;
    if (c == null) return const SizedBox.expand();
    // The size is given as the sensor lies, which is on its side.
    final size = c.value.previewSize!;
    final upright = MediaQuery.orientationOf(context) == Orientation.portrait;
    return FittedBox(
      fit: BoxFit.cover,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: upright ? size.shortestSide : size.longestSide,
        height: upright ? size.longestSide : size.shortestSide,
        child: CameraPreview(c),
      ),
    );
  }
}
