import 'package:flutter/material.dart';

/// Colours with a fixed job, beyond what the Material scheme covers.
class Hues extends ThemeExtension<Hues> {
  const Hues({
    required this.theirs,
    required this.landed,
    required this.unread,
    required this.verified,
    required this.quiet,
  });

  /// Incoming bubbles.
  final Color theirs;

  /// An outgoing bubble that has arrived but has not been read.
  final Color landed;
  final Color unread;
  final Color verified;
  final Color quiet;

  @override
  Hues copyWith() => this;
  @override
  Hues lerp(Hues? other, double t) => t < 0.5 ? this : other ?? this;
}

extension ThemeOf on BuildContext {
  ColorScheme get colors => Theme.of(this).colorScheme;
  Hues get hues => Theme.of(this).extension<Hues>()!;
  TextTheme get type => Theme.of(this).textTheme;
}

ThemeData burrowTheme(Brightness b) {
  final dark = b == Brightness.dark;
  const currant = Color(0xff5b2a6e);
  final ink = dark ? const Color(0xfff1ecf5) : const Color(0xff24142d);
  final ground = dark ? const Color(0xff1d1324) : const Color(0xfff3f4f9);
  final raised = dark ? const Color(0xff2a1d33) : Colors.white;
  final quiet = dark ? const Color(0xffb5a8bf) : const Color(0xff665a70);
  final scheme = ColorScheme.fromSeed(seedColor: currant, brightness: b)
      .copyWith(
        primary: dark ? const Color(0xffd9b3ea) : currant,
        onPrimary: dark ? const Color(0xff2d1238) : Colors.white,
        surface: ground,
        onSurface: ink,
        onSurfaceVariant: quiet,
        surfaceContainerLowest: raised,
        surfaceContainerLow: raised,
        surfaceContainer: raised,
        surfaceContainerHigh: raised,
        surfaceContainerHighest: dark
            ? const Color(0xff382843)
            : const Color(0xffe5e4ee),
        outline: dark ? const Color(0xff85768f) : const Color(0xff85798f),
        outlineVariant: dark
            ? const Color(0xff43324e)
            : const Color(0xffd8d6e2),
        error: dark ? const Color(0xffffb3a8) : const Color(0xffb3261e),
      );

  TextStyle t(double size, double weight, double height, [Color? c]) =>
      TextStyle(
        fontFamily: 'Schibsted Grotesk',
        fontSize: size,
        height: height,
        color: c ?? ink,
        fontWeight: FontWeight.values[(weight ~/ 100) - 1],
        fontVariations: [FontVariation('wght', weight)],
        letterSpacing: size > 24 ? -0.6 : 0,
      );

  final type = TextTheme(
    displaySmall: t(40, 700, 1.05),
    headlineMedium: t(30, 700, 1.15),
    headlineSmall: t(24, 700, 1.2),
    titleLarge: t(20, 700, 1.25),
    titleMedium: t(16, 600, 1.35),
    titleSmall: t(14, 600, 1.35),
    bodyLarge: t(16, 400, 1.4),
    bodyMedium: t(15, 400, 1.45),
    bodySmall: t(13, 400, 1.4, quiet),
    labelLarge: t(15, 600, 1.3),
    labelMedium: t(13, 600, 1.3),
    labelSmall: t(12, 500, 1.3, quiet),
  );

  return ThemeData(
    colorScheme: scheme,
    scaffoldBackgroundColor: ground,
    textTheme: type,
    fontFamily: 'Schibsted Grotesk',
    extensions: [
      Hues(
        theirs: dark ? const Color(0xff35273f) : Colors.white,
        landed: dark ? const Color(0xff4b3259) : const Color(0xffe3d3ec),
        unread: const Color(0xfff2b441),
        verified: dark ? const Color(0xff7fd3a8) : const Color(0xff1f7350),
        quiet: quiet,
      ),
    ],
    appBarTheme: AppBarTheme(
      backgroundColor: ground,
      foregroundColor: ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: type.titleLarge,
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(64, 52),
        textStyle: type.labelLarge,
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(64, 52),
        textStyle: type.labelLarge,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: raised,
      hintStyle: type.bodyLarge!.copyWith(color: quiet),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: scheme.outline),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: scheme.outline),
      ),
    ),
    listTileTheme: ListTileThemeData(
      titleTextStyle: type.titleMedium,
      subtitleTextStyle: type.bodySmall,
      iconColor: ink,
      minVerticalPadding: 12,
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: raised,
      showDragHandle: true,
    ),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
  );
}
