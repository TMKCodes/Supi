import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:burrow/call.dart';
import 'package:burrow/core/call_signal.dart';
import 'package:burrow/core/engine.dart';
import 'package:burrow/core/models.dart';
import 'package:burrow/core/nostr.dart';
import 'package:burrow/line.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';

import 'fake_line.dart';
import 'harness.dart';

/// Someone who can call, on their own phone.
class Caller {
  Caller(this.device) {
    calls = Calls(
      supported: false,
      microphone: () async {
        await gate?.future;
        return FakeLine.hold();
      },
      open: (video, forward) async {
        final l = line = FakeLine(video && modern)
          ..cameraWorks = cameraWorks
          ..forward = forward;
        lines.add(l);
        return l;
      },
    )..attach(device.engine);
    addTearDown(() async {
      await calls.detach();
      calls.dispose();
    });
  }

  final Device device;
  late final Calls calls;
  FakeLine? line;
  final lines = <FakeLine>[];

  /// Whether this version of the app knows video, and may use the camera.
  bool modern = true, cameraWorks = true;

  /// Holds back the microphone until completed.
  Completer<void>? gate;

  String get id => device.engine.me;
  CallStage? get stage => calls.current?.stage;
  List<String> notes(Caller other) => [
    for (final m in device.engine.messages(other.id).reversed)
      if (m.body.contains('oice call')) m.body,
  ];
}

Future<(Caller, Caller)> pair() async {
  final relay = await startRelay();
  final a = Device('Aino', [relay.url]), b = Device('Ben', [relay.url]);
  await befriend(a, b);
  return (Caller(a), Caller(b));
}

/// Three people in a group. Only Aino knows the other two.
Future<(String, List<Caller>)> trio() async {
  final relay = await startRelay();
  final a = Device('Aino', [relay.url]);
  final b = Device('Ben', [relay.url]), c = Device('Cai', [relay.url]);
  await befriend(a, b);
  await befriend(a, c);
  final g = await a.engine.createGroup('Trip', [b.engine.me, c.engine.me]);
  await until(
    () =>
        b.engine.group(g) != null &&
        c.engine.group(g) != null &&
        b.engine.isQuantumSafe(c.engine.me) &&
        c.engine.isQuantumSafe(b.engine.me),
    reason: 'the group introduces them',
  );
  return (g, [Caller(a), Caller(b), Caller(c)]);
}

/// Waits until two people have each other's description and key, then lets
/// them hear each other.
Future<void> linked(Caller x, Caller y) async {
  late FakeLine l, m;
  await until(() {
    for (l in x.lines.where((l) => !l.closed)) {
      for (m in y.lines.where((l) => !l.closed)) {
        if (l.mine != null && l.theirs == m.mine && m.theirs == l.mine) {
          return true;
        }
      }
    }
    return false;
  }, reason: '${x.device.name} and ${y.device.name} connect');
  expect(l.theirKey, m.key);
  expect(m.theirKey, l.key);
  l.onPath!(true);
  m.onPath!(true);
}

Future<void> talk(Caller a, Caller b) async {
  await a.calls.start(b.id);
  await until(() => b.stage == CallStage.incoming, reason: 'it rings');
  await until(() => a.stage == CallStage.ringing, reason: 'caller hears so');
  await b.calls.answer();
  await until(() => a.line?.theirs != null, reason: 'the answer arrives');
  a.line!.onPath!(true);
  b.line!.onPath!(true);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('a call rings, connects and ends', () async {
    final (a, b) = await pair();
    await a.calls.start(b.id);
    expect(a.stage, CallStage.calling);
    await until(() => b.stage == CallStage.incoming);
    await until(() => a.stage == CallStage.ringing);
    expect(b.calls.current!.name, 'Aino');
    // Nothing is opened, and no address given away, before answering.
    expect(b.line, isNull);

    await b.calls.answer();
    await until(() => a.line!.theirs != null);
    expect(a.line!.theirs, b.line!.mine);
    expect(b.line!.theirs, a.line!.mine);
    // Each direction has its own key.
    expect(a.line!.theirKey, b.line!.key);
    expect(b.line!.theirKey, a.line!.key);
    expect(a.line!.key, isNot(b.line!.key));

    a.line!.onPath!(true);
    b.line!.onPath!(true);
    expect(a.stage, CallStage.talking);
    await b.calls.mute();
    await b.calls.speaker();
    expect((b.line!.muted, b.line!.speaker), (true, true));

    await b.calls.hangUp();
    await until(() => a.calls.current!.isOver);
    await until(() => a.line!.closed && b.line!.closed);
    await until(() => a.notes(b).isNotEmpty && b.notes(a).isNotEmpty);
    expect(a.notes(b).single, 'Voice call, 1 s');
    expect(b.notes(a).single, 'Voice call, 1 s');
    expect(a.device.engine.chat(b.id)!.unread, 0);
  });

  test('a video call, and the camera during a call', () async {
    final (a, b) = await pair();
    await a.calls.start(b.id, video: true);
    await until(() => b.stage == CallStage.incoming);
    expect(b.calls.current!.isVideo, isTrue);
    // Neither seen nor shown before answering.
    expect((b.line, b.calls.current!.hasPicture), (null, false));
    await b.calls.answer();
    await until(() => a.line!.theirs != null);
    a.line!.onPath!(true);
    b.line!.onPath!(true);
    final ac = a.calls.current!, bc = b.calls.current!;
    expect((a.line!.camera, b.line!.camera), (true, true));
    expect((ac.theirCamera, bc.theirCamera), (true, true));
    expect((ac.speaker, a.line!.speaker), (true, true));

    await b.calls.camera();
    expect(b.line!.camera, isFalse);
    await until(() => !ac.theirCamera);
    await a.calls.flip();
    expect(a.line!.flips, 1);

    // Hidden, the camera goes off by itself, and comes back.
    a.calls.onLifecycle(AppLifecycleState.paused);
    await until(() => !a.line!.camera && !bc.theirCamera);
    a.calls.onLifecycle(AppLifecycleState.hidden);
    a.calls.onLifecycle(AppLifecycleState.inactive);
    expect(a.line!.camera, isFalse);
    a.calls.onLifecycle(AppLifecycleState.resumed);
    await until(() => a.line!.camera && bc.theirCamera);

    await a.calls.hangUp();
    await until(() => bc.isOver && a.line!.closed && b.line!.closed);
    expect((ac.hasPicture, bc.hasPicture), (false, false));
    List<String> notes(Caller x, Caller y) => [
      for (final m in x.device.engine.messages(y.id)) m.body,
    ];
    await until(() => notes(b, a).any((m) => m.startsWith('Video call, ')));

    // Answered without the camera, which can still follow.
    await b.calls.start(a.id, video: true);
    await until(() => a.stage == CallStage.incoming);
    await a.calls.answer(camera: false);
    await until(() => b.line!.theirs != null);
    a.line!.onPath!(true);
    b.line!.onPath!(true);
    expect((a.line!.camera, b.calls.current!.theirCamera), (false, false));
    await a.calls.camera();
    await until(() => b.calls.current!.theirCamera);
    await a.calls.hangUp();
    await until(() => b.calls.current!.isOver);

    await a.calls.start(b.id, video: true);
    await until(() => b.stage == CallStage.incoming);
    await a.calls.hangUp();
    await until(() => notes(b, a).contains('Missed video call'));
  });

  test('without a camera, or with an older version, there is sound', () async {
    final (a, b) = await pair();
    a.cameraWorks = false;
    b.modern = false;
    await a.calls.start(b.id, video: true);
    await until(() => b.stage == CallStage.incoming);
    await b.calls.answer(camera: false);
    await until(() => a.line!.theirs != null);
    a.line!.onPath!(true);
    b.line!.onPath!(true);
    final c = a.calls.current!;
    expect(c.stage, CallStage.talking);
    expect(c.camera, isFalse);
    expect(c.hint, contains('could not use the camera'));
    expect(b.calls.current!.theirCamera, isFalse);
    await a.calls.camera();
    expect(c.camera, isFalse);
    expect(c.hint, contains('newer version'));
  });

  test('declined, cancelled and busy', () async {
    final (a, b) = await pair();
    await a.calls.start(b.id);
    await until(() => b.stage == CallStage.incoming);
    await b.calls.hangUp();
    await until(() => a.calls.current!.isOver);
    expect(a.calls.current!.ending, 'Ben declined');
    await until(() => b.notes(a).length == 1);
    expect(b.notes(a), ['Voice call, declined']);
    expect(b.device.engine.chat(a.id)!.unread, 0);

    // Giving up before an answer leaves a missed call on the other phone.
    final heard = b.device.engine.incoming.first;
    await a.calls.start(b.id);
    await until(() => b.stage == CallStage.incoming);
    await a.calls.hangUp();
    expect((await heard).body, 'Missed voice call');
    expect(b.calls.current!.isOver, isTrue);
    expect(b.device.engine.chat(a.id)!.unread, 1);
    await b.device.engine.markRead(a.id);
    expect(b.device.engine.chat(a.id)!.unread, 0);

    // A second caller does not disturb the first call.
    final c = Device('Cai', a.device.relays);
    await befriend(c, b.device);
    final cc = Caller(c);
    await talk(a, b);
    await cc.calls.start(b.id);
    await until(() => cc.calls.current!.isOver);
    expect(cc.calls.current!.ending, 'Ben is in another call');
    expect((a.stage, b.stage), (CallStage.talking, CallStage.talking));
    await until(() => b.notes(cc).isNotEmpty);
    expect(b.notes(cc), ['Missed voice call']);
  });

  test('two people calling each other get one call', () async {
    final (a, b) = await pair();
    await Future.wait([a.calls.start(b.id), b.calls.start(a.id)]);
    await until(
      () =>
          a.stage == CallStage.connecting &&
          b.stage == CallStage.connecting &&
          a.line!.theirs != null &&
          b.line!.theirs != null,
      reason: 'both connect',
    );
    expect(a.calls.current!.id, b.calls.current!.id);
    expect(a.line!.theirs, b.line!.mine);
    expect(b.line!.theirs, a.line!.mine);
    expect(FakeLine.all.where((l) => !l.closed), hasLength(greaterThan(1)));
  });

  test('a lost path is replaced', () async {
    final (a, b) = await pair();
    await talk(a, b);
    final old = b.line!.mine;
    a.line!.onPath!(false);
    b.line!.onPath!(false);
    expect(a.stage, CallStage.lost);
    await until(() => b.line!.mine != old);
    await until(() => a.line!.theirs == b.line!.mine);
    expect(b.line!.theirs, a.line!.mine);
    expect(a.line!.moves, 1);
    a.line!.onPath!(true);
    b.line!.onPath!(true);
    expect((a.stage, b.stage), (CallStage.talking, CallStage.talking));

    // An answer to an earlier search is ignored.
    final before = a.line!.theirs;
    await b.device.engine.sendCall(
      CallSignal(
        a.id,
        a.calls.current!.id,
        CallStep.moved,
        sdp: 'old',
        turn: 7,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(a.line!.theirs, before);
  });

  test('a call that arrives late was missed', () async {
    final (a, b) = await pair();
    await b.calls.detach();
    await b.device.goOffline();
    await a.device.engine.sendCall(
      CallSignal(
        b.id,
        toHex(randomBytes(16)),
        CallStep.offer,
        sdp: 'x',
        key: randomBytes(32),
        at: DateTime.now().millisecondsSinceEpoch - 61000,
      ),
    );
    b.device.comeOnline();
    var rang = false;
    b.device.engine.calls.listen((_) => rang = true);
    await until(() => b.notes(a).isNotEmpty);
    expect(b.notes(a), ['Missed voice call']);
    expect(b.device.engine.chat(a.id)!.unread, 1);
    expect(rang, isFalse);
  });

  test('a relay that passes on calls is offered to both phones', () async {
    final plain = await startRelay();
    final able = await startRelay(calls: true);
    // Only the one who is called uses the relay that can do it.
    final x = Device('Aino', [plain.url]);
    final y = Device('Ben', [plain.url, able.url]);
    await befriend(x, y);
    final a = Caller(x), b = Caller(y);
    for (final (from, to) in [(a, b), (b, a)]) {
      await talk(from, to);
      final f = from.line!.forward!;
      expect((f.host, f.port), ('127.0.0.1', able.forwarder!.port));
      expect(to.line!.forward!.toJson(), f.toJson());
      await from.calls.hangUp();
      await until(() => to.calls.current?.isOver ?? true);
    }
  });

  test('without such a relay calls are direct, and start at once', () async {
    final (a, b) = await pair();
    final w = Stopwatch()..start();
    await talk(a, b);
    expect(w.elapsedMilliseconds, lessThan(1200));
    expect((a.line!.forward, b.line!.forward), (null, null));
  });

  test('without a microphone the call ends with a reason', () async {
    final (a, b) = await pair();
    a.calls.replaceSound(
      (_, _) async => FakeLine(),
      () async => throw NoMicrophone(),
    );
    await a.calls.start(b.id);
    expect(a.calls.current!.ending, contains('microphone'));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(b.calls.current, isNull);
  });

  test('hanging up while the microphone opens leaves it closed', () async {
    final (a, b) = await pair();
    a.gate = Completer();
    final starting = a.calls.start(b.id);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final ending = a.calls.hangUp();
    a.gate!.complete();
    await starting;
    await ending;
    expect(a.line, isNull);
    expect(FakeLine.held, 0);
  });

  test('strangers, forgeries and damaged calls do not ring', () async {
    final (a, b) = await pair();
    final c = Device('Cai', a.device.relays);
    await befriend(a.device, c);
    final group = await a.device.engine.createGroup('Trip', [
      b.id,
      c.engine.me,
    ]);
    await until(
      () =>
          c.engine.isQuantumSafe(b.id) &&
          b.device.engine.isQuantumSafe(c.engine.me),
      reason: 'the group introduces them',
    );
    expect(group, isNotEmpty);
    CallSignal offer(String to) => CallSignal(
      to,
      toHex(randomBytes(16)),
      CallStep.offer,
      sdp: 'x',
      key: randomBytes(32),
      at: DateTime.now().millisecondsSinceEpoch,
    );
    // Only met through the group.
    await c.engine.sendCall(offer(b.id));
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(b.calls.current, isNull);

    // Cannot end or answer someone else's call.
    await a.calls.start(b.id);
    await until(() => b.stage == CallStage.incoming);
    final id = a.calls.current!.id;
    await c.engine.sendCall(CallSignal(a.id, id, CallStep.end));
    await c.engine.sendCall(
      CallSignal(a.id, id, CallStep.answer, sdp: 'x', key: randomBytes(32)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(a.calls.current!.isOver, isFalse);
    expect(a.line!.theirs, isNull);

    final good = offer(b.id).toJson();
    for (final bad in <Map<String, dynamic>>[
      {...good, 'call': 'zz'},
      {
        ...good,
        'key': base64.encode([1, 2]),
      },
      {...good}..remove('sdp'),
      {...good, 'sdp': 'x' * 20000},
      {...good, 'step': 'explode'},
    ]) {
      expect(() => CallSignal.fromJson('c', bad), throwsA(anything));
    }
    expect(CallSignal.fromJson('c', good).sdp, 'x');
  });

  test('a group call connects everyone to everyone', () async {
    final (g, [a, b, c]) = await trio();
    await a.calls.startGroup(g);
    await until(
      () => b.stage == CallStage.incoming && c.stage == CallStage.incoming,
      reason: 'both ring',
    );
    expect(b.calls.callerName(b.calls.current!), 'Aino');
    expect(b.lines, isEmpty);
    await b.calls.answer();
    await linked(a, b);
    expect(a.stage, CallStage.talking);
    // Ben and Cai never met, and still get their own connection and keys.
    await c.calls.answer();
    await linked(a, c);
    await linked(b, c);
    for (final x in [a, b, c]) {
      expect(x.calls.current!.peers, hasLength(2));
      expect(x.lines.where((l) => !l.closed), hasLength(2));
    }
    await b.calls.mute();
    expect(b.lines.map((l) => l.muted), everyElement(isTrue));

    // One leaves, the others go on. Coming back works.
    await b.calls.hangUp();
    await until(() => a.calls.current!.peers.length == 1);
    await until(() => c.calls.current!.peers.length == 1);
    expect(a.stage, CallStage.talking);
    expect(b.lines.map((l) => l.closed), everyElement(isTrue));
    expect(b.calls.inCall(g), 2);
    await b.calls.startGroup(g);
    await linked(a, b);
    await linked(b, c);
    expect(a.calls.current!.peers, hasLength(2));

    await a.calls.hangUp();
    await c.calls.hangUp();
    await until(() => b.calls.current!.isOver);
    expect(b.calls.current!.ending, 'Everyone has left');
    expect(b.calls.inCall(g), 0);
    await until(() => FakeLine.held == 0, reason: 'the microphone is let go');
    await until(
      () => a.device.engine
          .messages(g)
          .any((m) => m.body.startsWith('Group call, ')),
    );
  });

  test('two start the same group call at once', () async {
    final (g, [a, b, c]) = await trio();
    await Future.wait([a.calls.startGroup(g), b.calls.startGroup(g)]);
    await linked(a, b);
    expect(a.lines, hasLength(1));
    expect(b.lines, hasLength(1));
    await until(() => c.stage == CallStage.incoming);
    await c.calls.hangUp();
    expect(c.calls.inCall(g), 2);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect((a.stage, b.stage), (CallStage.talking, CallStage.talking));
  });

  test('a group call nobody waited for was missed', () async {
    final (g, [a, b, c]) = await trio();
    await a.calls.startGroup(g);
    await until(() => b.stage == CallStage.incoming);
    await until(() => c.stage == CallStage.incoming);
    final heard = b.device.engine.incoming.first;
    await a.calls.hangUp();
    expect((await heard).body, 'Missed group call from Aino');
    expect(b.device.engine.chat(g)!.unread, 1);
    await b.device.engine.markRead(g);
    expect(b.device.engine.chat(g)!.unread, 0);
    expect(b.calls.inCall(g), 0);
  });

  test('someone removed from the group is cut off', () async {
    final (g, [a, b, c]) = await trio();
    await a.calls.startGroup(g);
    await until(() => b.stage == CallStage.incoming);
    await until(() => c.stage == CallStage.incoming);
    await b.calls.answer();
    await c.calls.answer();
    await linked(a, b);
    await linked(a, c);
    await linked(b, c);
    await a.device.engine.updateGroup(g, remove: [b.id]);
    await until(() => b.calls.current!.isOver);
    await until(() => a.calls.current!.peers.length == 1);
    await until(() => c.calls.current!.peers.length == 1);
    expect(b.lines.map((l) => l.closed), everyElement(isTrue));
    expect((a.stage, c.stage), (CallStage.talking, CallStage.talking));

    // Nor can they come back.
    for (final x in [a, c]) {
      await b.device.engine.sendCall(
        CallSignal(
          x.id,
          toHex(randomBytes(16)),
          CallStep.join,
          group: g,
          at: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 400));
    expect(a.calls.current!.peers.keys, [c.id]);
  });

  test('what a relay stores does not show that it is a call', () async {
    final (a, b) = await pair();
    await talk(a, b);
    await b.calls.hangUp();
    expect(
      a.device.engine.db
          .select("SELECT 1 FROM outbox WHERE payload LIKE '%\"call\"%'")
          .isEmpty,
      isTrue,
      reason: 'nothing about a call is left behind to be sent again',
    );
    expect(a.device.engine.messages(b.id), everyElement(isA<Message>()));
    expect(Engine.callLife.inSeconds, 60);
  });
}
