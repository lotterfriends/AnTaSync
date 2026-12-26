import 'dart:io';
import 'dart:typed_data';

import 'package:antasync/controller.dart';
import 'package:antasync/main.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('the file view browses, renames and deletes, and the appearance can be set', (tester) async {
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final home = Directory.systemTemp.createTempSync('antasync-files-');
    addTearDown(() => home.deleteSync(recursive: true));
    final letter = File('${home.path}/files/Documents/letter.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('Dear');
    final store = ConfigStore('${home.path}/config')
      ..save(
        DeviceConfig(
          server: Uri.parse('https://sync.example.org'),
          masterKey: Uint8List(32),
          deviceId: 'device',
          token: 'token',
          deviceName: 'PC',
          folder: '${home.path}/files',
        ),
      );
    final controller = AppController(store);
    controller.vault = await tester.runAsync<Vault?>(() => Vault.open(store));
    await tester.pumpWidget(AnTaSyncApp(controller: controller));

    await tester.tap(find.text('Documents'));
    await tester.pumpAndSettle();
    expect(find.text('letter.txt'), findsOneWidget);
    expect(find.byTooltip('Waiting to be synced'), findsOneWidget);

    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'reply.txt');
    await tester.tap(find.text('Rename').last);
    await tester.pumpAndSettle();
    expect(find.text('reply.txt'), findsOneWidget);
    expect(letter.existsSync(), isFalse);

    await tester.tap(find.byTooltip('Actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(File('${letter.parent.path}/reply.txt').existsSync(), isTrue);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(letter.parent.listSync(), isEmpty);

    await tester.tap(find.text('Sync'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Like the system'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dark').last);
    await tester.pumpAndSettle();
    expect(Theme.of(tester.element(find.text('Appearance'))).brightness, Brightness.dark);
    expect(AppController(store).themeMode, ThemeMode.dark);

    await tester.pumpWidget(const SizedBox());
  });
}
