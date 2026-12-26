import 'dart:io';

import 'package:antasync/controller.dart';
import 'package:antasync/main.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a device without a vault asks for the setup and explains wrong input', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    addTearDown(tester.view.reset);
    final controller = AppController(ConfigStore('${Directory.systemTemp.path}/antasync-does-not-exist'));
    await tester.pumpWidget(AnTaSyncApp(controller: controller));
    expect(find.text('Set up AnTaSync'), findsOneWidget);

    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();
    expect(find.text('This is not a complete pairing code.'), findsOneWidget);

    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create vault'));
    await tester.pumpAndSettle();
    expect(find.text('The server address is not valid.'), findsOneWidget);
  });

  testWidgets('the link of an invitation fills in the setup', (tester) async {
    tester.view.physicalSize = const Size(1200, 2400);
    addTearDown(tester.view.reset);
    final controller = AppController(ConfigStore('${Directory.systemTemp.path}/antasync-does-not-exist'));
    await tester.pumpWidget(AnTaSyncApp(controller: controller));
    await tester.tap(find.text('New'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).at(1), 'https://sync.example.org/join/#ABCDE-FGHIJ-KLMNO-PQRST');
    await tester.pumpAndSettle();
    expect(find.text('https://sync.example.org'), findsOneWidget);
    expect(find.text('ABCDE-FGHIJ-KLMNO-PQRST'), findsOneWidget);
  });
}
