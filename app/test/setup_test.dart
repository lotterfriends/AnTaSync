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
    expect(find.text('AnTaSync einrichten'), findsOneWidget);

    await tester.tap(find.text('Verbinden'));
    await tester.pumpAndSettle();
    expect(find.text('Das ist kein vollständiger Kopplungscode.'), findsOneWidget);

    await tester.tap(find.text('Neu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Tresor anlegen'));
    await tester.pumpAndSettle();
    expect(find.text('Die Adresse des Servers stimmt nicht.'), findsOneWidget);
  });
}
