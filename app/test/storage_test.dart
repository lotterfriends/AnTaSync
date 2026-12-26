import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync/controller.dart';
import 'package:antasync/home_page.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Only counts, instead of starting a real sync that would go on after the test.
class _Controller extends AppController {
  _Controller(super.store);

  int syncs = 0;

  @override
  void syncNow({bool allowMassDeletion = false}) => syncs++;
}

void main() {
  testWidgets('the storage on the server is shown, and older versions can be deleted', (tester) async {
    tester.view.physicalSize = const Size(400, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final home = Directory.systemTemp.createTempSync('antasync-storage-');
    addTearDown(() => home.deleteSync(recursive: true));
    // The tests of Flutter replace HTTP by a client that refuses everything.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);

    var old = 250000000;
    final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      if (request.method == 'DELETE' && request.uri.path == '/v1/history') old = 0;
      final usage = {'used': 600000000 + old, 'old': old, 'limit': 1000000000};
      request.response
        ..write(jsonEncode(usage))
        ..close();
    });

    final store = ConfigStore('${home.path}/config')
      ..save(
        DeviceConfig(
          server: Uri.parse('http://127.0.0.1:${server.port}'),
          masterKey: Uint8List(32),
          deviceId: 'device',
          token: 'token',
          deviceName: 'PC',
          folder: '${home.path}/files',
        ),
      );
    final controller = _Controller(store);
    controller.vault = await tester.runAsync<Vault?>(() => Vault.open(store));

    Future<void> waitFor(Finder finder) async {
      for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(finder, findsOneWidget);
    }

    await tester.pumpWidget(MaterialApp(home: StatusView(controller: controller)));
    await waitFor(find.text('850 MB of 1.0 GB used, 250 MB of it by older versions and deleted files'));
    await tester.tap(find.text('Make room'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await waitFor(find.text('600 MB of 1.0 GB used'));
    expect(find.text('Make room'), findsNothing);
    expect(controller.syncs, 1, reason: 'what did not fit may do so now');

    // Ends the timers of idle connections.
    controller.vault!.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
