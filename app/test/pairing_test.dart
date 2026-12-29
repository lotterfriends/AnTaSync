import 'dart:convert';
import 'dart:io';

import 'package:antasync/controller.dart';
import 'package:antasync/devices_page.dart';
import 'package:antasync/main.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Joins without starting to sync.
class _Controller extends AppController {
  _Controller(super.store);

  @override
  Future<void> adopt(Vault newVault) async {
    vault = newVault;
    addTearDown(newVault.close);
  }
}

void main() {
  testWidgets('a new device gets in with a short code, once the other one agrees', (tester) async {
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final home = Directory.systemTemp.createTempSync('antasync-pairing-');
    addTearDown(() => home.deleteSync(recursive: true));
    // The tests of Flutter replace HTTP by a client that refuses everything.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);

    late final Uri url;
    final server = (await tester.runAsync(() async {
      final socket = await ServerSocket.bind('127.0.0.1', 0);
      url = Uri.parse('http://127.0.0.1:${socket.port}');
      await socket.close();
      final process = await Process.start(
        Platform.environment['NODE'] ?? 'node',
        [File('../server/src/main.ts').absolute.path],
        environment: {
          'ANTASYNC_DATA': '${home.path}/server',
          'ANTASYNC_PORT': '${url.port}',
          'ANTASYNC_SETUP_TOKEN': 'setup-token-for-the-tests',
        },
      );
      await process.stdout.transform(utf8.decoder).firstWhere((text) => text.contains('listening'));
      return process;
    }))!;
    addTearDown(() async {
      server.kill(ProcessSignal.sigkill);
      // Windows does not delete its files while it is still running.
      await server.exitCode;
    });
    final laptop = (await tester.runAsync(
      () => Vault.create(
        ConfigStore('${home.path}/laptop/config'),
        server: url,
        setupToken: 'setup-token-for-the-tests',
        deviceName: 'Laptop',
        folder: '${home.path}/laptop/files',
      ),
    ))!;
    addTearDown(laptop.close);

    Future<void> waitFor(Finder finder) async {
      for (var i = 0; i < 300 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(seconds: 1));
      expect(finder, findsWidgets);
    }

    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pump();
    }

    final phone = _Controller(ConfigStore('${home.path}/phone/config'));
    // Both devices side by side.
    await tester.pumpWidget(
      Row(
        textDirection: TextDirection.ltr,
        children: [
          Expanded(
            child: MaterialApp(home: PairingPage(vault: laptop)),
          ),
          Expanded(child: AnTaSyncApp(controller: phone)),
        ],
      ),
    );
    final setup = find.byType(AnTaSyncApp), offering = find.byType(PairingPage);
    Finder field(String label) => find.descendant(of: setup, matching: find.widgetWithText(TextField, label));
    String shownCode() {
      final texts = tester.widgetList<SelectableText>(
        find.descendant(of: offering, matching: find.byType(SelectableText)),
      );
      return texts.single.data!;
    }

    await waitFor(find.descendant(of: offering, matching: find.byType(SelectableText)));
    expect(find.text('Server: $url'), findsOneWidget);
    expect(find.text('https://antasync.de'), findsOneWidget);
    await tester.enterText(field('Server address'), '$url');
    await tester.enterText(field('Name of this device'), 'Anna’s phone');

    // The last digit is wrong.
    final first = shownCode();
    final wrong = first.substring(0, 10) + (first.endsWith('0') ? '1' : '0');
    await tester.enterText(field('Code'), wrong);
    await tap(find.text('Connect'));
    await waitFor(find.textContaining('Someone entered a wrong code'));
    await waitFor(find.textContaining('The code was wrong, the other device refused'));
    await tap(find.text('New code'));
    await waitFor(find.descendant(of: offering, matching: find.byType(SelectableText)));

    await tester.enterText(field('Code'), shownCode());
    await tap(find.text('Connect'));
    await waitFor(find.text('Connect “Anna’s phone”?'));
    await waitFor(find.textContaining('Now confirm on the other device'));
    expect(phone.vault, isNull);
    await tap(find.descendant(of: offering, matching: find.widgetWithText(FilledButton, 'Connect')));
    await waitFor(find.textContaining('can fetch the key now'));
    for (var i = 0; i < 300 && phone.vault == null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(phone.vault!.config.masterKey, laptop.config.masterKey);
    expect(phone.vault!.config.deviceName, 'Anna’s phone');

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 3));
  });

  testWidgets('the long code needs no server address', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    addTearDown(tester.view.reset);
    final controller = AppController(ConfigStore('${Directory.systemTemp.path}/antasync-does-not-exist'));
    await tester.pumpWidget(AnTaSyncApp(controller: controller));
    expect(find.text('Server address'), findsOneWidget);
    await tester.enterText(find.widgetWithText(TextField, 'Code'), 'antasync1:abc');
    await tester.pump();
    expect(find.text('Server address'), findsNothing);
  });
}
