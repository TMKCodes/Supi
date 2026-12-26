import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import '../core/engine.dart';
import 'theme.dart';

class EngineScope extends InheritedWidget {
  const EngineScope({super.key, required this.engine, required super.child});

  /// Null until a profile exists.
  final Engine? engine;

  static Engine of(BuildContext c) =>
      c.getInheritedWidgetOfExactType<EngineScope>()!.engine!;

  @override
  bool updateShouldNotify(EngineScope old) => old.engine != engine;
}

/// Rebuilds whenever something in the messenger changes.
class Live extends StatelessWidget {
  const Live({super.key, required this.builder});

  final Widget Function(BuildContext context, Engine engine) builder;

  @override
  Widget build(BuildContext context) {
    final engine = EngineScope.of(context);
    return StreamBuilder(
      stream: engine.changes,
      builder: (context, _) => builder(context, engine),
    );
  }
}

Future<T?> push<T>(BuildContext context, Widget page) =>
    Navigator.of(context).push<T>(MaterialPageRoute(builder: (_) => page));

void toast(BuildContext context, String text) => ScaffoldMessenger.of(context)
  ..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(text)));

Future<bool> confirm(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        titleTextStyle: c.type.titleLarge,
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: c.colors.error),
            onPressed: () => Navigator.pop(c, true),
            child: Text(action),
          ),
        ],
      ),
    ) ??
    false;

/// The person's profile picture. Without one, a pattern of tunnels drawn from
/// their identity key, which is the same on every phone.
class Avatar extends StatelessWidget {
  const Avatar(this.id, {super.key, this.size = 48});

  final String id;
  final double size;

  @override
  Widget build(BuildContext context) {
    final pattern = CustomPaint(size: Size.square(size), painter: _Tunnels(id));
    final picture = context
        .getInheritedWidgetOfExactType<EngineScope>()
        ?.engine
        ?.picture(id);
    return ExcludeSemantics(
      child: picture == null
          ? pattern
          : ClipOval(
              child: Image.memory(
                picture,
                width: size,
                height: size,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => pattern,
              ),
            ),
    );
  }
}

class _Tunnels extends CustomPainter {
  _Tunnels(this.id) : bytes = sha256.convert(id.codeUnits).bytes;

  final String id;
  final List<int> bytes;

  static const _grounds = [
    Color(0xff5b2a6e),
    Color(0xff1f5c63),
    Color(0xff8a3350),
    Color(0xff34497f),
    Color(0xff7a4a1c),
    Color(0xff2f6146),
  ];
  static const _tunnels = [
    Color(0xfff6d998),
    Color(0xffe6d5f0),
    Color(0xffbfe6dc),
    Color(0xffffcdbd),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final r = size.width / 2;
    final centre = Offset(r, r);
    canvas.drawCircle(
      centre,
      r,
      Paint()..color = _grounds[bytes[0] % _grounds.length],
    );
    final pen = Paint()
      ..color = _tunnels[bytes[1] % _tunnels.length]
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = r * 0.17;
    for (var ring = 0; ring < 3; ring++) {
      final radius = r * (0.18 + ring * 0.29);
      final start = bytes[2 + ring] / 256 * 2 * pi;
      final sweep = pi * (0.55 + bytes[5 + ring] / 256 * 0.95);
      canvas.drawArc(
        Rect.fromCircle(center: centre, radius: radius),
        start,
        sweep,
        false,
        pen,
      );
      if (ring < 2) {
        final a = start + sweep;
        final dir = Offset(cos(a), sin(a));
        canvas.drawLine(
          centre + dir * radius,
          centre + dir * (radius + r * 0.29),
          pen,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_Tunnels old) => old.id != id;
}

String clock(BuildContext c, DateTime t) => TimeOfDay.fromDateTime(t).format(c);

String dayName(BuildContext c, DateTime t) {
  final now = DateTime.now();
  final days = DateTime(
    now.year,
    now.month,
    now.day,
  ).difference(DateTime(t.year, t.month, t.day)).inHours;
  if (days < 12) return 'Today';
  if (days < 36) return 'Yesterday';
  return MaterialLocalizations.of(c).formatMediumDate(t);
}
