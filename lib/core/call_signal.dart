import 'dart:convert';
import 'dart:typed_data';

import 'forwarder.dart';

enum CallStep {
  /// Starts a call.
  offer,

  /// The other phone has received the offer and rings.
  ringing,
  answer,

  /// The caller's network changed, so the phones look for a new path.
  move,
  moved,
  end,

  /// The sender turned the camera on or off, see [CallSignal.video].
  camera,

  /// In a group, to every member: starts a call, or joins the one that is on.
  start,
  join,

  /// The reply from someone who is in the call already.
  here,

  /// The reply when no more people fit.
  full,
}

/// One message between two phones that sets up or ends a call. The sound itself
/// goes directly from phone to phone and never through here.
class CallSignal {
  const CallSignal(
    this.contact,
    this.call,
    this.step, {
    this.sdp,
    this.key,
    this.why,
    this.at = 0,
    this.turn = 0,
    this.group,
    this.video = false,
    this.forward,
    this.device,
  });

  /// The account.
  final String contact;

  /// Which of its devices. Null sends it to all of them.
  final String? device;

  /// Random identifier of the call between two phones. With [CallStep.start],
  /// [CallStep.join], [CallStep.here] and a group's [CallStep.end], it instead
  /// stands for the sender's stay in the group call.
  final String call;
  final CallStep step;

  /// Network addresses and the fingerprint of the connection's certificate.
  final String? sdp;

  /// Encrypts the sound that the sender of this signal will send.
  final Uint8List? key;

  /// `busy`, `declined`, or `taken` by another device, with [CallStep.end].
  final String? why;

  /// When an offer was made, in milliseconds.
  final int at;

  /// Which search for a new path this belongs to, with [CallStep.move] and
  /// [CallStep.moved].
  final int turn;

  /// The group whose call this is about. Null for a call between two people.
  final String? group;

  /// Whether the sender's camera is on, with [CallStep.offer],
  /// [CallStep.answer] and [CallStep.camera].
  final bool video;

  /// A relay to use if there is no direct path, with [CallStep.offer].
  final Forward? forward;

  static const _maxSdp = 16000;

  Map<String, dynamic> toJson() => {
    'call': call,
    'step': step.name,
    'sdp': ?sdp,
    if (key != null) 'key': base64.encode(key!),
    'why': ?why,
    'g': ?group,
    if (_dated.contains(step)) 'at': at,
    if (turn > 0) 'turn': turn,
    if (video) 'video': true,
    'forward': ?forward?.toJson(),
  };

  static const _dated = {CallStep.offer, CallStep.start, CallStep.join};
  static const _groupOnly = {
    CallStep.start,
    CallStep.join,
    CallStep.here,
    CallStep.full,
  };

  /// Throws when a field that [step] needs is missing or not plausible.
  factory CallSignal.fromJson(
    String contact,
    Map<String, dynamic> j, {
    String? device,
  }) {
    final call = j['call'] as String;
    final step = CallStep.values.byName(j['step'] as String);
    final sdp = j['sdp'] as String?;
    final key = j['key'] == null ? null : base64.decode(j['key'] as String);
    final needsKey = step == CallStep.offer || step == CallStep.answer;
    final needsSdp =
        needsKey || step == CallStep.move || step == CallStep.moved;
    final group = j['g'] as String?;
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(call) ||
        (group == null && _groupOnly.contains(step)) ||
        (needsSdp && (sdp == null || sdp.length > _maxSdp)) ||
        (needsKey && key?.length != 32)) {
      throw const FormatException('bad call');
    }
    return CallSignal(
      contact,
      call,
      step,
      device: device,
      sdp: sdp,
      key: key,
      why: j['why'] as String?,
      group: group,
      at: _dated.contains(step) ? j['at'] as int : 0,
      turn: j['turn'] as int? ?? 0,
      video: j['video'] == true,
      forward: step == CallStep.offer && j['forward'] != null
          ? Forward.fromJson(j['forward'] as Map<String, dynamic>)
          : null,
    );
  }
}
