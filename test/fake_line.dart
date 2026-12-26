import 'dart:typed_data';

import 'package:burrow/core/nostr.dart';
import 'package:burrow/line.dart';

/// A line without a microphone. Two of them connect once each has been given
/// the description and the key that the other one made.
class FakeLine extends Line {
  FakeLine() {
    all.add(this);
  }

  /// How many parts of the app hold the pretend microphone.
  static int held = 0;
  static Future<Future<void> Function()> hold() async {
    held++;
    return () async => held--;
  }

  static final all = <FakeLine>[];
  static int _made = 0;

  @override
  final Uint8List key = randomBytes(32);

  /// The path these descriptions belong to.
  String? mine;
  String? theirs;
  Uint8List? theirKey;
  bool closed = false, muted = false, speaker = false;
  int moves = 0;

  String _make() => mine = 'path ${_made++}';

  @override
  Future<String> offer() async => _make();

  @override
  Future<String> answer(String offer, Uint8List k) async {
    theirs = offer;
    theirKey = k;
    return _make();
  }

  @override
  Future<void> accept(String answer, Uint8List k) async {
    theirKey = k;
    theirs = answer;
  }

  @override
  Future<String> move() async {
    moves++;
    return _make();
  }

  @override
  Future<String> follow(String offer) async {
    theirs = offer;
    return _make();
  }

  @override
  Future<void> settle(String answer) async => theirs = answer;

  @override
  Future<void> setMuted(bool on) async => muted = on;
  @override
  Future<void> setSpeaker(bool on) async => speaker = on;
  @override
  Future<void> close() async => closed = true;
}
