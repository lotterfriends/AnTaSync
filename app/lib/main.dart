import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'background.dart';
import 'controller.dart';
import 'desktop.dart';
import 'home_page.dart';
import 'setup_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initBackgroundSync();
  final controller = AppController(await openConfigStore());
  await controller.init();
  if (Platform.isLinux) await TrayIcon(controller).show();
  runApp(AnTaSyncApp(controller: controller));
}

class AnTaSyncApp extends StatelessWidget {
  const AnTaSyncApp({super.key, required this.controller});

  final AppController controller;

  static final _light = _theme(Brightness.light);
  static final _dark = _theme(Brightness.dark);

  static ThemeData _theme(Brightness brightness) => ThemeData(
    colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF00696E), brightness: brightness),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) => MaterialApp(
      title: 'AnTaSync',
      theme: _light,
      darkTheme: _dark,
      themeMode: controller.themeMode,
      home: controller.vault == null ? SetupPage(controller: controller) : HomePage(controller: controller),
    ),
  );
}
