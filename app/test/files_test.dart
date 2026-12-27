import 'dart:io';
import 'dart:typed_data';

import 'package:antasync/controller.dart';
import 'package:antasync/main.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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
    await tester.enterText(find.byType(EditableText).last, 'reply.txt');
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

  testWidgets('on a phone, files are found, selected, sorted and shown as a grid', (tester) async {
    tester.view.physicalSize = const Size(400, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final home = Directory.systemTemp.createTempSync('antasync-phone-');
    addTearDown(() => home.deleteSync(recursive: true));
    void put(String path, int size, int day) => File('${home.path}/files/$path')
      ..createSync(recursive: true)
      ..writeAsBytesSync(Uint8List(size))
      ..setLastModifiedSync(DateTime(2026, 1, day));
    put('a.txt', 30, 1);
    put('b.txt', 10, 2);
    put('Work/deep/budget.pdf', 20, 3);
    final store = ConfigStore('${home.path}/config')
      ..save(
        DeviceConfig(
          server: Uri.parse('https://sync.example.org'),
          masterKey: Uint8List(32),
          deviceId: 'device',
          token: 'token',
          deviceName: 'Phone',
          folder: '${home.path}/files',
        ),
      );
    final controller = AppController(store);
    controller.vault = await tester.runAsync<Vault?>(() => Vault.open(store));
    await tester.pumpWidget(AnTaSyncApp(controller: controller));

    double top(String name) => tester.getTopLeft(find.text(name)).dy;
    expect(top('Work'), lessThan(top('a.txt')));
    expect(top('a.txt'), lessThan(top('b.txt')));
    await tester.tap(find.byTooltip('Sort'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Size'));
    await tester.pumpAndSettle();
    expect(top('b.txt'), lessThan(top('a.txt')));
    expect(top('Work'), lessThan(top('b.txt')));
    await tester.tap(find.byTooltip('Show as a grid'));
    await tester.pumpAndSettle();
    expect(top('b.txt'), top('Work'));
    expect((AppController(store).fileOrder, AppController(store).showsGrid), (FileOrder.size, true));

    Future<void> search(String text) async {
      await tester.enterText(find.byType(EditableText), text);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() async {
        for (var i = 0; i < 100 && find.text('budget.pdf').evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
        }
      });
    }

    await search('BUDGET');
    expect(find.text('budget.pdf'), findsOneWidget);
    expect(find.textContaining('Work/deep'), findsOneWidget);
    expect(find.text('a.txt'), findsNothing);
    // The back button of the phone ends the search first.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('a.txt'), findsOneWidget);

    // A folder, and a file that goes along with it.
    await search('e');
    expect(find.text('deep'), findsOneWidget);
    await tester.tap(find.byTooltip('Select'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Select all'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    expect(Directory('${home.path}/files/Work').listSync(), isEmpty);
    await tester.tap(find.byTooltip('End the search'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Actions').last);
    await tester.pumpAndSettle();
    expect(find.text('Create a download link'), findsOneWidget);
    await tester.tapAt(const Offset(200, 20));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('a.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('b.txt'));
    await tester.pumpAndSettle();
    // One that fails does not stop the others.
    File('${home.path}/files/a.txt').deleteSync();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(File('${home.path}/files/b.txt').existsSync(), isFalse);
    expect(find.textContaining('a.txt: '), findsOneWidget);
    put('a.txt', 30, 1);
    put('b.txt', 10, 2);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    controller.setFileOrder(FileOrder.name, reversed: false);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Stop selecting'));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('a.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('b.txt'));
    await tester.pumpAndSettle();
    expect(find.text('2 selected'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(Directory('${home.path}/files').listSync().map((entry) => p.basename(entry.path)), ['Work']);
    expect(find.text('AnTaSync'), findsOneWidget);

    await tester.tap(find.text('Work'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Work'), findsOneWidget);

    await tester.tap(find.text('Devices'));
    await tester.pump();
    await tester.tap(find.byTooltip('Add'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('New folder'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).last, 'Photos');
    await tester.tap(find.text('Create'));
    await tester.pumpAndSettle();
    expect(Directory('${home.path}/files/Photos').existsSync(), isTrue);

    await tester.pumpWidget(const SizedBox());
  });
}
