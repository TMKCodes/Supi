import 'dart:io';

import 'package:burrow/call.dart';
import 'package:flutter_test/flutter_test.dart';

import 'call_test.dart' show Caller, talk;
import 'call_test.dart' as two show linked;
import 'harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  /// Aino with one device, Ben with a phone and a computer.
  Future<(Caller, Caller, Caller, String)> three() async {
    final relay = await startRelay();
    final a = Device('Aino', [relay.url]), b = Device('Ben', [relay.url]);
    await befriend(a, b);
    final b2 = await linked(b, 'Computer');
    await met([a, b, b2]);
    final g = await a.engine.createGroup('Trip', [b.engine.me]);
    await until(() => b.engine.group(g) != null && b2.engine.group(g) != null);
    return (Caller(a), Caller(b), Caller(b2), g);
  }

  Future<void> bothRing(Caller b, Caller c) => until(
    () => b.stage == CallStage.incoming && c.stage == CallStage.incoming,
    reason: 'both ring',
  );

  Future<void> over(Caller x, String ending) async {
    await until(
      () => x.calls.current == null || x.calls.current!.isOver,
      reason: 'it stops on ${x.device.name}',
    );
    expect(x.calls.current?.ending, ending);
  }

  test('every device rings, and the first to answer gets the call', () async {
    final (a, b, c, _) = await three();
    await a.calls.start(b.id);
    await bothRing(b, c);
    await c.calls.answer();
    await over(b, 'Answered on another device');
    await two.linked(a, c);
    expect((a.stage, c.stage), (CallStage.talking, CallStage.talking));
    expect(b.line, isNull);
    // What the other one says now changes nothing.
    await c.calls.camera();
    await until(() => a.calls.current!.theirCamera);
    await a.calls.hangUp();
    await over(c, 'Call ended');
    expect(b.notes(a), isEmpty, reason: 'not missed');
    expect(b.device.engine.chat(a.id)!.unread, 0);
  });

  test('declined on one device, it stops on the other', () async {
    final (a, b, c, _) = await three();
    await a.calls.start(b.id);
    await bothRing(b, c);
    await b.calls.hangUp();
    await over(a, 'Ben declined');
    await over(c, 'Declined on another device');
    expect(c.notes(a), isEmpty);
  });

  test('a missed call is seen everywhere once it is seen', () async {
    final (a, b, c, _) = await three();
    await a.calls.start(b.id);
    await bothRing(b, c);
    await a.calls.hangUp();
    for (final x in [b, c]) {
      await until(
        () => x.device.engine.chat(a.id)!.unread == 1,
        reason: 'missed on ${x.device.name}',
      );
      expect(x.notes(a), ['Missed voice call']);
    }
    await c.device.engine.markRead(a.id);
    await until(() => b.device.engine.chat(a.id)!.unread == 0);
  });

  test('busy on one device, the other can still answer', () async {
    final (a, b, c, _) = await three();
    final d = Device('Dev', a.device.relays);
    await befriend(b.device, d);
    await met([d, b.device, c.device]);
    final e = Caller(d);
    await e.calls.start(b.id);
    await bothRing(b, c);
    await b.calls.answer();
    await two.linked(e, b);
    await over(c, 'Answered on another device');
    await a.calls.start(b.id);
    await until(
      () => c.calls.current?.chat == a.id && c.stage == CallStage.incoming,
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(a.stage, CallStage.ringing);
    await c.calls.answer();
    await two.linked(a, c);
    expect(b.stage, CallStage.talking);
  });

  test('calling from a linked device', () async {
    final (a, _, c, _) = await three();
    await talk(c, a);
    expect(a.calls.current!.name, 'Ben');
    expect(a.calls.current!.chat, c.id);
    await c.calls.hangUp();
    await over(a, 'Call ended');
  });

  test('a group call is taken on one device, and can change over', () async {
    final (a, b, c, g) = await three();
    await a.calls.startGroup(g);
    await bothRing(b, c);
    await b.calls.answer();
    await two.linked(a, b);
    await over(c, 'Answered on another device');
    await until(() => c.calls.current == null);
    await c.calls.startGroup(g);
    await over(b, 'The call goes on on your other device');
    await two.linked(a, c);
    expect(a.calls.current!.peers.keys, [b.id]);
    expect(a.stage, CallStage.talking);
  });
}
