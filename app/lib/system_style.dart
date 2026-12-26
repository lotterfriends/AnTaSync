import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'controller.dart';
import 'desktop.dart';

const _brandColor = Color(0xFF00696E);

/// The themes of the app, made from what the system looks like: on Android the colors that follow
/// the wallpaper, on a PC the colors and the font of the desktop. The other side of the channel is
/// style.cc for Linux, style.cpp for Windows, Desktop.swift for macOS, and MainActivity.kt.
class SystemStyle extends ChangeNotifier with WidgetsBindingObserver {
  SystemStyle(this._controller) {
    WidgetsBinding.instance.addObserver(this);
    _channel.setMethodCallHandler((_) => _read());
    _controller.addListener(_onSettings);
    unawaited(_read());
  }

  static const _channel = MethodChannel('antasync/style');

  final AppController _controller;
  late ThemeData light = _build(Brightness.light);
  late ThemeData dark = _build(Brightness.dark);
  Map<String, Object?> _system = const {};
  Brightness? _readFor;

  Brightness get _brightness => switch (_controller.themeMode) {
    ThemeMode.light => Brightness.light,
    ThemeMode.dark => Brightness.dark,
    ThemeMode.system => WidgetsBinding.instance.platformDispatcher.platformBrightness,
  };

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_onSettings);
    _channel.setMethodCallHandler(null);
    super.dispose();
  }

  void _onSettings() {
    if (_brightness != _readFor) unawaited(_read());
  }

  @override
  void didChangePlatformBrightness() => _onSettings();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The wallpaper may have changed in the meantime.
    if (Platform.isAndroid && state == AppLifecycleState.resumed) unawaited(_read());
  }

  Future<void> _read() async {
    final brightness = _readFor = _brightness;
    try {
      final system = await _channel.invokeMapMethod<String, Object?>('read', brightness == Brightness.dark);
      // Changed again while waiting: the later call brings the right answer.
      if (system == null || brightness != _readFor) return;
      _system = system;
    } on MissingPluginException {
      return;
    }
    light = _build(Brightness.light);
    dark = _build(Brightness.dark);
    notifyListeners();
  }

  Color? _color(String key) => switch (_system[key]) {
    final int argb => Color(argb),
    _ => null,
  };

  ThemeData _build(Brightness brightness) {
    final accent = _color('accent')?.withValues(alpha: 1) ?? _brandColor;
    final scheme = ColorScheme.fromSeed(seedColor: accent, brightness: brightness);
    return isDesktop ? _desktop(accent, scheme) : ThemeData(colorScheme: scheme);
  }

  ThemeData _desktop(Color accent, ColorScheme base) {
    final dark = base.brightness == Brightness.dark;
    var window = dark ? const Color(0xFF2D2D2D) : const Color(0xFFF4F4F4);
    var content = dark ? const Color(0xFF242424) : const Color(0xFFFFFFFF);
    var text = dark ? const Color(0xFFF2F2F2) : const Color(0xFF242424);
    var border = Color.lerp(window, text, 0.18)!;
    // A theme that only exists in the other brightness is of no use here.
    if (_color('window') case final color? when (color.computeLuminance() < 0.3) == dark) {
      window = color;
      content = _color('content') ?? content;
      text = _color('text') ?? text;
      border = _color('border') ?? border;
    }
    Color mix(double amount) => Color.lerp(window, text, amount)!;
    final onAccent = _contrast(Colors.white, accent) >= 3 ? Colors.white : Colors.black;
    final readableAccent = _readable(accent, content, text);
    final tint = Color.lerp(content, accent, dark ? 0.3 : 0.15)!;
    final scheme = base.copyWith(
      primary: readableAccent,
      onPrimary: _contrast(Colors.white, readableAccent) >= 3 ? Colors.white : Colors.black,
      secondaryContainer: tint,
      onSecondaryContainer: text,
      surface: content,
      onSurface: text,
      onSurfaceVariant: Color.lerp(content, text, 0.75),
      surfaceContainerLowest: content,
      surfaceContainerLow: window,
      surfaceContainer: window,
      surfaceContainerHigh: window,
      surfaceContainerHighest: mix(0.08),
      outline: mix(0.45),
      outlineVariant: border,
      surfaceTint: Colors.transparent,
    );
    final font = switch (_system['font']) {
      final String name => name,
      _ => null,
    };
    final fontSize = switch (_system['fontSize']) {
      final double size => size.clamp(9.0, 28.0),
      _ => 14.0,
    };
    final plain = ThemeData(colorScheme: scheme, fontFamily: font);
    // Desktops use one size for nearly everything, and headings that are only a little larger.
    final textTheme = plain.textTheme.copyWith(
      titleLarge: plain.textTheme.titleLarge!.copyWith(fontSize: fontSize * 1.2, fontWeight: FontWeight.w600),
      headlineSmall: plain.textTheme.headlineSmall!.copyWith(fontSize: fontSize * 1.2, fontWeight: FontWeight.w600),
      titleMedium: plain.textTheme.titleMedium!.copyWith(fontSize: fontSize, letterSpacing: 0),
      bodyLarge: plain.textTheme.bodyLarge!.copyWith(fontSize: fontSize, letterSpacing: 0),
      bodyMedium: plain.textTheme.bodyMedium!.copyWith(fontSize: fontSize, letterSpacing: 0),
      bodySmall: plain.textTheme.bodySmall!.copyWith(fontSize: fontSize * 0.88, letterSpacing: 0),
      labelLarge: plain.textTheme.labelLarge!.copyWith(fontSize: fontSize, letterSpacing: 0),
    );
    RoundedRectangleBorder rounded(double radius) =>
        RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(radius)));
    final button = ButtonStyle(shape: WidgetStatePropertyAll(rounded(6)));
    return plain.copyWith(
      textTheme: textTheme,
      splashFactory: NoSplash.splashFactory,
      scaffoldBackgroundColor: content,
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.linux: _QuickFade(),
          TargetPlatform.windows: _QuickFade(),
          TargetPlatform.macOS: _QuickFade(),
        },
      ),
      appBarTheme: AppBarTheme(
        toolbarHeight: 48,
        backgroundColor: window,
        scrolledUnderElevation: 0,
        shape: Border(bottom: BorderSide(color: border)),
        titleTextStyle: textTheme.bodyMedium!.copyWith(fontWeight: FontWeight.w700),
      ),
      listTileTheme: ListTileThemeData(
        titleTextStyle: textTheme.bodyMedium,
        subtitleTextStyle: textTheme.bodySmall!.copyWith(color: scheme.onSurfaceVariant),
        selectedColor: text,
      ),
      cardTheme: CardThemeData(elevation: 0, shape: rounded(8)),
      dialogTheme: DialogThemeData(shape: rounded(12)),
      popupMenuTheme: PopupMenuThemeData(
        shape: rounded(8).copyWith(side: BorderSide(color: border)),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: button.copyWith(
          backgroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled) ? null : accent,
          ),
          foregroundColor: WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.disabled) ? null : onAccent,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(style: button),
      textButtonTheme: TextButtonThemeData(style: button),
      iconButtonTheme: IconButtonThemeData(style: button),
      segmentedButtonTheme: SegmentedButtonThemeData(style: button),
    );
  }
}

double _contrast(Color a, Color b) {
  final (x, y) = (a.computeLuminance(), b.computeLuminance());
  return x > y ? (x + 0.05) / (y + 0.05) : (y + 0.05) / (x + 0.05);
}

/// Moves [color] towards the text color until it can be read on [background].
Color _readable(Color color, Color background, Color text) {
  for (var amount = 0.0; amount < 1; amount += 0.1) {
    final mixed = Color.lerp(color, text, amount)!;
    if (_contrast(mixed, background) >= 4.5) return mixed;
  }
  return text;
}

/// Desktop programs switch pages without much movement.
class _QuickFade extends PageTransitionsBuilder {
  const _QuickFade();

  @override
  Duration get transitionDuration => const Duration(milliseconds: 120);

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => FadeTransition(opacity: animation, child: child);
}
