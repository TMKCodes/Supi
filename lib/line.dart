import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/widgets.dart' show Widget;
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'core/forwarder.dart';
import 'core/nostr.dart';
import 'platform.dart';

/// Opens a line that may carry a picture. It goes through the relay in [forward]
/// only when there is no direct path.
typedef OpenLine = Future<Line> Function(bool video, Forward? forward);

/// The microphone may not be used.
class NoMicrophone implements Exception {}

/// The camera may not be used, or something else is using it.
class NoCamera implements Exception {}

/// The direct connection between two phones that carries the sound of a call,
/// and the picture if it was opened for that.
abstract class Line {
  /// Encrypts what this phone sends. The other phone needs it.
  Uint8List get key;

  /// Called with true when sound can flow and false when the path is lost.
  void Function(bool connected)? onPath;

  Future<String> offer();
  Future<String> answer(String offer, Uint8List theirKey);
  Future<void> accept(String answer, Uint8List theirKey);

  /// Looks for a new path after a network change: the caller's [move], the
  /// other side's [follow], and [settle] back at the caller.
  Future<String> move();
  Future<String> follow(String offer);
  Future<void> settle(String answer);

  Future<void> setMuted(bool on);

  /// With [gently], a connected headset keeps the sound.
  Future<void> setSpeaker(bool on, {bool gently = false});

  /// Whether the other phone can show a picture too. Known once it has replied.
  bool get hasVideo;
  Future<void> setCamera(bool on);

  /// Changes between the front and the back camera.
  Future<void> flipCamera();
  Widget picture({required bool mine});
  Future<void> close();
}

/// WebRTC, whose own encryption is set up with elliptic curves. Every frame of
/// sound and picture is therefore first encrypted with a key that travelled inside a
/// quantum resistant message.
class WebRtcLine extends Line {
  WebRtcLine._(this._pc, this._mic, this._keys, this._letGo, this._video);

  /// These tell a phone its own public address, which is needed to find a path
  /// between two home networks. They learn that address and nothing else.
  static const addressServers = [
    'stun:stun.nextcloud.com:443',
    'stun:stun.cloudflare.com:3478',
  ];

  final RTCPeerConnection _pc;
  final MediaStream _mic;
  final KeyProvider _keys;
  final Future<void> Function() _letGo;

  /// Whether this line may carry a picture.
  final bool _video;
  final _cryptors = <FrameCryptor>[];
  final _gathered = <Completer<void>>[];
  bool _closed = false;

  @override
  final Uint8List key = randomBytes(32);

  /// The library would always ask for video if this did not say otherwise.
  Map<String, dynamic> _wanted({bool newPath = false}) => {
    'mandatory': {
      'OfferToReceiveAudio': true,
      'OfferToReceiveVideo': _video,
      if (newPath) 'IceRestart': true,
    },
    'optional': <Object>[],
  };

  // One microphone serves every line, since a group call has several.
  static Future<MediaStream>? _shared;
  static int _users = 0;

  /// Keeps the microphone open until the returned function is called.
  static Future<Future<void> Function()> holdMicrophone() async {
    _users++;
    var held = true;
    Future<void> letGo() async {
      if (!held) return;
      held = false;
      if (--_users > 0) return;
      final mic = _shared;
      _shared = null;
      if (mic == null) return;
      final m = await mic;
      for (final t in m.getTracks()) {
        await t.stop();
      }
      await m.dispose();
      // Only the last one may do this, or the others would fall silent.
      if (Platform.isAndroid && _users == 0) {
        await Helper.clearAndroidCommunicationDevice();
      }
    }

    try {
      await (_shared ??= _openMicrophone());
    } catch (_) {
      _shared = null;
      await letGo();
      rethrow;
    }
    return letGo;
  }

  static Future<MediaStream> _openMicrophone() async {
    try {
      return await navigator.mediaDevices.getUserMedia({
        'audio': {
          'echoCancellation': true,
          'noiseSuppression': true,
          'autoGainControl': true,
        },
        'video': false,
      });
    } catch (_) {
      throw NoMicrophone();
    }
  }

  // Closing one connection, or taking the microphone off it, makes the library
  // stop the microphone for all of them. A line that ends while others go on is
  // therefore only silenced, and closed together with the last one.
  static int _open = 0;
  static final _silenced = <WebRtcLine>[];

  static Future<Line> open(bool video, Forward? forward) async {
    _open++;
    try {
      return await _make(video, forward);
    } catch (_) {
      _open--;
      rethrow;
    }
  }

  static Future<Line> _make(bool video, Forward? forward) async {
    final letGo = await holdMicrophone();
    KeyProvider? keys;
    RTCPeerConnection? pc;
    try {
      keys = await frameCryptorFactory.createDefaultKeyProvider(
        KeyProviderOptions(
          sharedKey: false,
          ratchetSalt: Uint8List.fromList('burrow call'.codeUnits),
          ratchetWindowSize: 0,
          discardFrameWhenCryptorNotReady: true,
          keyDerivationAlgorithm: KeyDerivationAlgorithm.kHKDF,
        ),
      );
      pc = await createPeerConnection({
        'iceServers': [
          {'urls': addressServers},
          if (forward != null)
            {
              'urls': ['turn:${forward.host}:${forward.port}?transport=udp'],
              'username': forward.user,
              'credential': forward.password,
            },
        ],
        'sdpSemantics': 'unified-plan',
        'bundlePolicy': 'max-bundle',
        'rtcpMuxPolicy': 'require',
      });
      final line = WebRtcLine._(pc, await _shared!, keys, letGo, video);
      await line._prepare();
      return line;
    } catch (_) {
      await pc?.close();
      await pc?.dispose();
      await keys?.dispose();
      await letGo();
      rethrow;
    }
  }

  Future<void> _prepare() async {
    _pc.onIceGatheringState = (s) {
      if (s != RTCIceGatheringState.RTCIceGatheringStateComplete) return;
      for (final c in _gathered) {
        if (!c.isCompleted) c.complete();
      }
      _gathered.clear();
    };
    _pc.onConnectionState = (s) {
      if (_closed) return;
      switch (s) {
        case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
          onPath?.call(true);
        case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
            RTCPeerConnectionState.RTCPeerConnectionStateFailed:
          onPath?.call(false);
        default:
      }
    };
    if (_video) {
      await _mine.initialize();
      await _theirs.initialize();
      _pc.onTrack = (e) {
        if (_closed || e.track.kind != 'video' || e.streams.isEmpty) return;
        unawaited(
          _theirs
              .setSrcObject(stream: e.streams.first, trackId: e.track.id)
              .catchError((Object _) {}),
        );
      };
    }
    await _keys.setKey(participantId: 'me', index: 0, key: key);
    await _protectMine(await _pc.addTrack(_mic.getAudioTracks().first, _mic));
  }

  Future<void> _protectMine(RTCRtpSender sender) async => _protect(
    await frameCryptorFactory.createFrameCryptorForRtpSender(
      participantId: 'me',
      sender: sender,
      algorithm: Algorithm.kAesGcm,
      keyProvider: _keys,
    ),
  );

  // --- picture -------------------------------------------------------------

  final _mine = RTCVideoRenderer(), _theirs = RTCVideoRenderer();
  RTCRtpSender? _sender;
  MediaStream? _camera;
  bool _front = true;
  @override
  bool hasVideo = false;

  /// Replaced when trying this out on a computer.
  static Future<MediaStream> Function() openCamera = () =>
      navigator.mediaDevices.getUserMedia({
        'audio': false,
        'video': {
          'facingMode': 'user',
          'width': 640,
          'height': 480,
          'frameRate': 24,
        },
      });

  /// Prepares the way for the picture, so that the camera can be turned on and
  /// off later without agreeing on the connection again.
  Future<void> _prepareVideo(RTCRtpSender sender) async {
    _sender = sender;
    final p = sender.parameters;
    for (final e in p.encodings ?? const <RTCRtpEncoding>[]) {
      e.maxBitrate = 1000000;
    }
    try {
      await sender.setParameters(p);
    } catch (_) {
      // Then WebRTC decides by itself how much to send.
    }
    await _showCamera();
  }

  /// Whether what the camera sends is encrypted. That can only be set up once
  /// there is a camera: the library crashes on a sender without a track.
  bool _sealed = false;
  Future<void> _showing = Future.value();

  /// Sends what the camera sees now, or nothing. One at a time.
  Future<void> _showCamera() =>
      _showing = _showing.catchError((Object _) {}).then((_) async {
        final sender = _sender;
        if (sender == null) return;
        final track = _camera?.getVideoTracks().firstOrNull;
        if (track == null || _sealed) return sender.replaceTrack(track);
        // Black until it is encrypted.
        track.enabled = false;
        await sender.replaceTrack(track);
        try {
          await _protectMine(sender);
        } catch (_) {
          await sender.replaceTrack(null);
          rethrow;
        }
        _sealed = true;
        track.enabled = true;
      });

  static bool _offersVideo(String sdp) =>
      RegExp(r'^m=video [1-9]', multiLine: true).hasMatch(sdp);

  @override
  Future<void> setCamera(bool on) async {
    if (!_video || _closed && on || on == (_camera != null)) return;
    if (!on) {
      final c = _camera!;
      _camera = null;
      await _each([
        _showCamera,
        () => _mine.setSrcObject(),
        for (final t in c.getTracks()) t.stop,
        c.dispose,
      ]);
      return;
    }
    final MediaStream c;
    try {
      c = await openCamera();
    } catch (_) {
      throw NoCamera();
    }
    _camera = c;
    if (_closed) return setCamera(false);
    _front = true;
    await _mine.setSrcObject(stream: c);
    await _showCamera();
  }

  @override
  Future<void> flipCamera() async {
    final t = _camera?.getVideoTracks().firstOrNull;
    if (t != null) _front = await Helper.switchCamera(t);
  }

  @override
  Widget picture({required bool mine}) => RTCVideoView(
    mine ? _mine : _theirs,
    // As in a mirror, but not what the back camera sees.
    mirror: mine && _front,
    objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
  );

  Future<void> _protect(FrameCryptor c) async {
    _cryptors.add(c);
    if (!await c.setKeyIndex(0) || !await c.setEnabled(true)) {
      throw StateError('encryption did not start');
    }
  }

  /// Must be done before a path exists, so that nothing is ever taken as is.
  Future<void> _openTheirs(Uint8List theirKey) async {
    await _keys.setKey(participantId: 'them', index: 0, key: theirKey);
    for (final r in await _pc.getReceivers()) {
      await _protect(
        await frameCryptorFactory.createFrameCryptorForRtpReceiver(
          participantId: 'them',
          receiver: r,
          algorithm: Algorithm.kAesGcm,
          keyProvider: _keys,
        ),
      );
    }
  }

  /// Sets the description and waits until it names this phone's addresses.
  Future<String> _describe(RTCSessionDescription d) async {
    final done = Completer<void>();
    _gathered.add(done);
    await _pc.setLocalDescription(d);
    await done.future.timeout(const Duration(seconds: 3), onTimeout: () {});
    return (await _pc.getLocalDescription())!.sdp!;
  }

  @override
  Future<String> offer() async {
    if (_video) {
      final t = await _pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(
          direction: TransceiverDirection.SendRecv,
          streams: [_mic],
        ),
      );
      await _prepareVideo(t.sender);
    }
    return _describe(await _pc.createOffer(_wanted()));
  }

  @override
  Future<String> answer(String offer, Uint8List theirKey) async {
    await _pc.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
    await _openTheirs(theirKey);
    if (_video && _offersVideo(offer)) {
      for (final t in await _pc.getTransceivers()) {
        if (t.receiver.track?.kind != 'video') continue;
        await t.setDirection(TransceiverDirection.SendRecv);
        await t.sender.setStreams([_mic]);
        await _prepareVideo(t.sender);
        hasVideo = true;
        break;
      }
    }
    return _describe(await _pc.createAnswer(_wanted()));
  }

  @override
  Future<void> accept(String answer, Uint8List theirKey) async {
    await _openTheirs(theirKey);
    await settle(answer);
    hasVideo = _video && _offersVideo(answer);
  }

  @override
  Future<String> move() async =>
      _describe(await _pc.createOffer(_wanted(newPath: true)));

  @override
  Future<String> follow(String offer) async {
    await _pc.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
    return _describe(await _pc.createAnswer(_wanted()));
  }

  @override
  Future<void> settle(String answer) =>
      _pc.setRemoteDescription(RTCSessionDescription(answer, 'answer'));

  @override
  Future<void> setMuted(bool on) async {
    for (final t in _mic.getAudioTracks()) {
      t.enabled = !on;
    }
  }

  @override
  Future<void> setSpeaker(bool on, {bool gently = false}) => onDesktop
      ? Future.value()
      : on && gently
      ? Helper.setSpeakerphoneOnButPreferBluetooth()
      : Helper.setSpeakerphoneOn(on);

  /// For tests: how much sound arrived and could be decrypted and played.
  Future<List<StatsReport>> stats() => _pc.getStats();

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    onPath = null;
    // Nobody waits for the other calls to end before the camera goes off.
    await setCamera(false);
    await _silence();
    _silenced.add(this);
    if (--_open > 0) return;
    final all = _silenced.toList();
    _silenced.clear();
    for (final l in all) {
      await l._end();
    }
  }

  /// Nothing said here reaches the other phone any more, and the other way
  /// round, even if that phone keeps the connection up.
  Future<void> _silence() => _each([
    // From here on, what is sent is encrypted with a key that nobody has.
    () => _keys.setKey(participantId: 'me', index: 0, key: randomBytes(32)),
    () => _keys.setKey(participantId: 'them', index: 0, key: randomBytes(32)),
    () async {
      for (final r in await _pc.getReceivers()) {
        r.track?.enabled = false;
      }
    },
  ]);

  Future<void> _end() => _each([
    if (_video) ...[_mine.dispose, _theirs.dispose],
    for (final c in _cryptors) c.dispose,
    _pc.close,
    _pc.dispose,
    _keys.dispose,
    _letGo,
  ]);

  /// Runs every step even when one before it fails: above all, the microphone
  /// must be let go.
  static Future<void> _each(List<Future<void> Function()> steps) async {
    for (final step in steps) {
      try {
        await step();
      } catch (_) {}
    }
  }
}
