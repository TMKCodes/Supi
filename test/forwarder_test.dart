import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:burrow/core/forwarder.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

const allocate = 0x003, refresh = 0x004, permit = 0x008, bind = 0x009;
const send = 0x016, given = 0x017;

/// Speaks to the forwarder as WebRTC does.
class Phone {
  Phone(this._s, this.port) {
    _s.listen((e) {
      if (e != RawSocketEvent.read) return;
      for (Datagram? d; (d = _s.receive()) != null;) {
        final b = d!.data;
        if (b[0] >> 6 == 1) {
          got.add(utf8.decode(b.sublist(4)));
          continue;
        }
        final m = TurnMessage.parse(b);
        if (m.type == given) {
          got.add(utf8.decode(m.all[0x13]!.first));
        } else {
          _replies[m.id]?.complete(m);
        }
      }
    });
    addTearDown(_s.close);
  }

  static Future<Phone> open(int port) async =>
      Phone(await RawDatagramSocket.bind('127.0.0.1', 0), port);

  final RawDatagramSocket _s;
  final int port;
  final got = <String>[];
  final _replies = <String, Completer<TurnMessage>>{};
  String? nonce;
  late TurnAddress address;

  void raw(List<int> b) => _s.send(b, InternetAddress('127.0.0.1'), port);

  /// The reply's error code, or 0.
  Future<int> ask(
    int type,
    (String, String)? login, [
    List<(int, List<int>)> what = const [],
  ]) async {
    final id = [for (var i = 0; i < 12; i++) Random().nextInt(256)];
    final c = _replies[id.join(' ')] = Completer();
    raw(
      TurnMessage.write(
        type,
        id,
        [
          ...what,
          if (login != null) ...[
            (0x06, utf8.encode(login.$1)),
            (0x14, utf8.encode('supi')),
            (0x15, utf8.encode(nonce ?? '')),
          ],
        ],
        login == null
            ? null
            : Uint8List.fromList(
                md5.convert(utf8.encode('${login.$1}:supi:${login.$2}')).bytes,
              ),
      ),
    );
    final m = await c.future.timeout(const Duration(seconds: 2));
    nonce = m.text(0x15) ?? nonce;
    if (m.all[0x16] case final a?) address = TurnAddress.read(a.first);
    final e = m.all[0x09]?.first;
    return e == null ? 0 : e[2] * 100 + e[3];
  }

  Future<int> signIn((String, String) login) async {
    await ask(allocate, null, udp);
    return ask(allocate, login, udp);
  }

  void say(TurnAddress to, String text) => raw(
    TurnMessage.write(send, List.filled(12, 1), [
      (0x12, to.write()),
      (0x13, utf8.encode(text)),
    ]),
  );
}

const udp = [
  (0x19, [17, 0, 0, 0]),
];

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 60));

void main() {
  late Forwarder f;
  setUp(() async => f = await Forwarder.start());
  tearDown(() => f.stop());

  test('two phones that agreed can talk, and nobody else', () async {
    final login = f.newUser();
    final a = await Phone.open(f.port), b = await Phone.open(f.port);
    expect(await a.signIn(login), 0);
    expect(await b.signIn(login), 0);
    a.say(b.address, 'nobody agreed');
    await settle();
    expect(await a.ask(permit, login, [(0x12, b.address.write())]), 0);
    a.say(b.address, 'only one agreed');
    await settle();
    expect(b.got, isEmpty);
    expect(await b.ask(permit, login, [(0x12, a.address.write())]), 0);
    a.say(b.address, 'hello');
    b.say(a.address, 'hi');
    await settle();
    expect(
      [a.got, b.got],
      [
        ['hi'],
        ['hello'],
      ],
    );

    // A shorter form for the rest of the call.
    expect(
      await a.ask(bind, login, [
        (0x0C, [0x40, 0, 0, 0]),
        (0x12, b.address.write()),
      ]),
      0,
    );
    a.raw([0x40, 0, 0, 3, ...utf8.encode('yes')]);
    b.say(a.address, 'good');
    await settle();
    expect((a.got.last, b.got.last), ('good', 'yes'));

    // Someone who never signed in.
    final c = await Phone.open(f.port);
    c.say(b.address, 'let me in');
    c.raw([0x40, 0, 0, 3, ...utf8.encode('yes')]);
    await settle();
    expect(b.got.length, 2);

    expect(await b.ask(refresh, login, [(0x0D, List.filled(4, 0))]), 0);
    a.say(b.address, 'too late');
    await settle();
    expect((b.got.length, f.places), (2, 1));
  });

  test('it reaches nothing outside', () async {
    final login = f.newUser();
    final a = await Phone.open(f.port);
    await a.signIn(login);
    final target = await RawDatagramSocket.bind('127.0.0.1', 0);
    addTearDown(target.close);
    var hit = false;
    target.listen((e) => hit = hit || e == RawSocketEvent.read);
    final there = TurnAddress(Uint8List.fromList([127, 0, 0, 1]), target.port);
    await a.ask(permit, login, [(0x12, there.write())]);
    a.say(there, 'hello');
    await settle();
    expect(hit, isFalse);
    expect(f.passedOn, 0);
  });

  test('the password is needed, and does not work for ever', () async {
    final (user, password) = f.newUser();
    final a = await Phone.open(f.port);
    expect(await a.ask(allocate, null, udp), 401);
    expect(await a.ask(allocate, (user, 'x$password'), udp), 401);
    final (_, other) = f.newUser();
    expect(await a.ask(allocate, (user, other), udp), 401);
    // Nobody can make up a name that lasts longer.
    expect(await a.ask(allocate, ('9$user', password), udp), 401);
    // Nor use what the relay told another address.
    final b = await Phone.open(f.port)
      ..nonce = a.nonce;
    expect(await b.ask(allocate, (user, password), udp), 438);
    expect(f.places, 0);
    expect(await a.ask(allocate, (user, password), udp), 0);
    expect(await a.ask(refresh, f.newUser()), 437);
    // Only so many for one call.
    final codes = [
      for (var i = 0; i < 24; i++)
        await (await Phone.open(f.port)).signIn((user, password)),
    ];
    expect(codes.where((c) => c == 0).length, 23);
    expect(codes.last, 486);
  });

  test('nonsense does no harm', () async {
    final r = Random(5);
    final a = await Phone.open(f.port);
    final real = TurnMessage.write(allocate, List.filled(12, 3), udp);
    for (var i = 0; i < 2000; i++) {
      final b = i.isEven
          ? [for (var j = 0; j < r.nextInt(80); j++) r.nextInt(256)]
          : ([...real]..[r.nextInt(real.length)] = r.nextInt(256));
      if (b.isNotEmpty) a.raw(b);
    }
    await settle();
    expect(await a.signIn(f.newUser()), 0);
  });

  test('what a contact names has to be plausible', () {
    final good = const Forward('relay.example.org', 3478, 'a:b', 'c=').toJson();
    expect(Forward.fromJson(good).toJson(), good);
    for (final (k, v) in [
      ('host', 'a?x=1'),
      ('host', ''),
      ('port', 0),
      ('port', 70000),
      ('user', 'a b'),
      ('pass', 'x' * 101),
    ]) {
      expect(() => Forward.fromJson({...good, k: v}), throwsFormatException);
    }
  });
}
