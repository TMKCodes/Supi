import 'dart:async';

import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'core/engine.dart';
import 'core/forwarder.dart';
import 'line.dart';

/// A WebRTC connection that carries only text, for messages and attachments that
/// go straight to the other phone. What it carries is already sealed.
class WebRtcWire extends Wire {
  WebRtcWire._(this._pc);

  final RTCPeerConnection _pc;
  RTCDataChannel? _channel;
  final _gathered = Completer<void>();
  bool _closed = false;

  /// Kept low, so that a message does not queue behind a long video.
  static const _room = 256 * 1024;

  static Future<Wire> open({Forward? forward}) async {
    final pc = await createPeerConnection({
      'iceServers': [
        {'urls': WebRtcLine.addressServers},
        if (forward != null)
          {
            'urls': ['turn:${forward.host}:${forward.port}?transport=udp'],
            'username': forward.user,
            'credential': forward.password,
          },
      ],
      'sdpSemantics': 'unified-plan',
    });
    final w = WebRtcWire._(pc);
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete &&
          !w._gathered.isCompleted) {
        w._gathered.complete();
      }
    };
    pc.onConnectionState = (s) {
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected ||
          s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          s == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        w._tell(false);
      }
    };
    pc.onDataChannel = w._use;
    return w;
  }

  void _tell(bool open) {
    if (!_closed) onOpen?.call(open);
  }

  void _use(RTCDataChannel c) {
    _channel = c;
    c.onMessage = (m) {
      if (!_closed && !m.isBinary) onText?.call(m.text);
    };
    void state(RTCDataChannelState? s) {
      if (s == RTCDataChannelState.RTCDataChannelOpen) _tell(true);
      if (s == RTCDataChannelState.RTCDataChannelClosed) _tell(false);
    }

    c.onDataChannelState = state;
    // It may have opened before anyone listened.
    state(c.state);
  }

  /// Sets the description and waits until it names this phone's addresses.
  Future<String> _describe(RTCSessionDescription d) async {
    await _pc.setLocalDescription(d);
    await _gathered.future.timeout(
      const Duration(milliseconds: 1500),
      onTimeout: () {},
    );
    return (await _pc.getLocalDescription())!.sdp!;
  }

  // Without this the library would ask for sound and picture.
  static const _nothingElse = {
    'mandatory': {'OfferToReceiveAudio': false, 'OfferToReceiveVideo': false},
    'optional': <Object>[],
  };

  @override
  Future<String> offer() async {
    _use(await _pc.createDataChannel('supi', RTCDataChannelInit()));
    return _describe(await _pc.createOffer(_nothingElse));
  }

  @override
  Future<String> answer(String offer) async {
    await _pc.setRemoteDescription(RTCSessionDescription(offer, 'offer'));
    return _describe(await _pc.createAnswer(_nothingElse));
  }

  @override
  Future<void> accept(String answer) =>
      _pc.setRemoteDescription(RTCSessionDescription(answer, 'answer'));

  @override
  Future<void> send(String text) async {
    final c = _channel;
    if (_closed || c == null) throw StateError('closed');
    while (await c.getBufferedAmount() > _room) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (_closed) throw StateError('closed');
    }
    await c.send(RTCDataChannelMessage(text));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _channel?.close();
    } catch (_) {
      // Lost already.
    }
    await _pc.close();
    await _pc.dispose();
  }
}
