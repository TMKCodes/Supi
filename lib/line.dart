import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'core/nostr.dart';

/// The microphone may not be used.
class NoMicrophone implements Exception {}

/// The direct connection between two phones that carries the sound of a call.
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
  Future<void> setSpeaker(bool on);
  Future<void> close();
}

/// WebRTC, whose own encryption is set up with elliptic curves. Every sound
/// frame is therefore first encrypted with a key that travelled inside a
/// quantum resistant message.
class WebRtcLine extends Line {
  WebRtcLine._(this._pc, this._mic, this._keys, this._letGo);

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
  final _cryptors = <FrameCryptor>[];
  final _gathered = <Completer<void>>[];
  bool _closed = false;

  @override
  final Uint8List key = randomBytes(32);

  /// Sound only. The library would otherwise also ask for video.
  static Map<String, dynamic> _wanted({bool newPath = false}) => {
    'mandatory': {
      'OfferToReceiveAudio': true,
      'OfferToReceiveVideo': false,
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

  static Future<Line> open() async {
    _open++;
    try {
      return await _make();
    } catch (_) {
      _open--;
      rethrow;
    }
  }

  static Future<Line> _make() async {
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
        ],
        'sdpSemantics': 'unified-plan',
        'bundlePolicy': 'max-bundle',
        'rtcpMuxPolicy': 'require',
      });
      final line = WebRtcLine._(pc, await _shared!, keys, letGo);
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
    await _keys.setKey(participantId: 'me', index: 0, key: key);
    final sender = await _pc.addTrack(_mic.getAudioTracks().first, _mic);
    await _protect(
      await frameCryptorFactory.createFrameCryptorForRtpSender(
        participantId: 'me',
        sender: sender,
        algorithm: Algorithm.kAesGcm,
        keyProvider: _keys,
      ),
    );
  }

  Future<void> _protect(FrameCryptor c) async {
    _cryptors.add(c);
    if (!await c.setKeyIndex(0) || !await c.setEnabled(true)) {
      throw StateError('sound encryption did not start');
    }
  }

  /// Must be done before a path exists, so that no sound is ever taken as is.
  Future<void> _openTheirs(Uint8List theirKey) async {
    await _keys.setKey(participantId: 'them', index: 0, key: theirKey);
    for (final r in await _pc.getReceivers()) {
      if (r.track?.kind != 'audio') continue;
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
  Future<String> offer() async => _describe(await _pc.createOffer(_wanted()));

  @override
  Future<String> answer(String offer, Uint8List theirKey) async {
    await _pc.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
    await _openTheirs(theirKey);
    return _describe(await _pc.createAnswer(_wanted()));
  }

  @override
  Future<void> accept(String answer, Uint8List theirKey) async {
    await _openTheirs(theirKey);
    await settle(answer);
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
  Future<void> setSpeaker(bool on) => Helper.setSpeakerphoneOn(on);

  /// For tests: how much sound arrived and could be decrypted and played.
  Future<List<StatsReport>> stats() => _pc.getStats();

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    onPath = null;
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
