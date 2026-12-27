import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'background.dart';
import 'controller.dart';
import 'desktop.dart';
import 'home_page.dart';
import 'links.dart';
import 'setup_page.dart';
import 'system_style.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initBackgroundSync();
  final controller = AppController(await openConfigStore());
  await controller.init();
  if (isDesktop) await TrayIcon(controller).show();
  final links = AppLinks();
  await links.init();
  unawaited(controller.updates.start());
  runApp(AnTaSyncApp(controller: controller, links: links));
}

class AnTaSyncApp extends StatefulWidget {
  const AnTaSyncApp({super.key, required this.controller, this.links});

  final AppController controller;
  final AppLinks? links;

  @override
  State<AnTaSyncApp> createState() => _AnTaSyncAppState();
}

class _AnTaSyncAppState extends State<AnTaSyncApp> {
  late final _style = SystemStyle(widget.controller);

  @override
  void dispose() {
    _style.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.controller, _style]),
    builder: (context, _) => MaterialApp(
      title: 'AnTaSync',
      theme: _style.light,
      darkTheme: _style.dark,
      themeMode: widget.controller.themeMode,
      home: widget.controller.vault == null
          ? SetupPage(controller: widget.controller, links: widget.links)
          : HomePage(controller: widget.controller, links: widget.links),
    ),
  );
}
