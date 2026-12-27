import 'dart:convert';
import 'dart:io';

import 'package:antasync/controller.dart';
import 'package:antasync/main.dart';
import 'package:antasync/text_page.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('a text keeps its line ends and its byte order mark', () {
    final bytes = Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode('ä\r\nb')]);
    final content = TextContent.decode(bytes);
    expect(content.text, 'ä\nb');
    expect(content.encode(content.text), bytes);
    expect(utf8.decode(TextContent.decode(utf8.encode('a')).encode('a\nb')), 'a\nb');
    expect(TextContent.decode(Uint8List.fromList([0x47, 0xFC])).editable, isFalse);
    expect(TextContent.decode(utf8.encode('a\r\n"b\nc"')).editable, isFalse);
    expect(utf8.decode(TextContent.decode(utf8.encode('a\rb')).encode('a\nc')), 'a\rc');
    expect(['a.md', 'x/B.TXT', '.env', 'README', 'a.txt/b', 'c.jpg', 'txt'].map(isText), [
      true,
      true,
      true,
      false,
      false,
      false,
      false,
    ]);
  });

  testWidgets('a text file opens in the app and can be changed', (tester) async {
    final home = Directory.systemTemp.createTempSync('antasync-text-');
    addTearDown(() {
      try {
        home.deleteSync(recursive: true);
      } on FileSystemException {
        // On Windows, the sync that saving started may still have files open.
      }
    });
    final note = File('${home.path}/files/note.md')
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '# Trip\n\nBring a **jacket**. ![photo](https://example.org/x.png)\n\n- [x] Tent\n\n<div>\nCall home\n</div>\n\n<!-- hidden -->\n',
      );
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
    final controller = AppController(store)..themeMode = ThemeMode.dark;
    controller.vault = await tester.runAsync<Vault?>(() => Vault.open(store));
    await tester.pumpWidget(AnTaSyncApp(controller: controller));
    final editor = find.byType(EditableText);

    await tester.tap(find.text('note.md'));
    await tester.pumpAndSettle();
    expect(find.text('Trip'), findsOneWidget);
    expect(find.textContaining('jacket'), findsOneWidget);
    expect(find.text('[photo]'), findsOneWidget);
    expect(find.textContaining('Call home'), findsOneWidget);
    expect(find.textContaining('hidden'), findsNothing);
    expect(editor, findsNothing);

    // Going back asks first.
    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
    expect(controller.confirmQuit, isNull);
    await tester.enterText(editor, 'New');
    expect(controller.confirmQuit, isNotNull);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(editor).controller.text, 'New');

    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await tester.pumpAndSettle();
    expect(note.readAsStringSync(), 'New');
    expect(controller.confirmQuit, isNull);
    expect(editor, findsNothing);
    expect(find.text('New'), findsOneWidget);

    // Someone else is faster.
    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(editor, 'Mine');
    note.writeAsStringSync('Theirs');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(note.readAsStringSync(), 'Theirs');
    final copy = note.parent.listSync().whereType<File>().singleWhere((file) => file.path.contains('(conflict PC '));
    expect(copy.readAsStringSync(), 'Mine');
    expect(find.text('Mine'), findsOneWidget);

    await tester.tap(find.byTooltip('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(editor, 'Not this');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.text('Mine'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('note.md'), findsOneWidget);
    expect(copy.readAsStringSync(), 'Mine');

    await tester.pumpWidget(const SizedBox());
  });
}
