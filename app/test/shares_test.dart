import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync/shares_page.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('links are listed and can be withdrawn', (tester) async {
    final home = Directory.systemTemp.createTempSync('antasync-shares-');
    addTearDown(() => home.deleteSync(recursive: true));
    // The tests of Flutter replace HTTP by a client that refuses everything.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);

    final shares = <Map<String, Object?>>[];
    final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.method == 'DELETE') {
        shares.removeWhere((share) => request.uri.path.endsWith(share['shareId']! as String));
        request.response.statusCode = 204;
      } else {
        request.response.write(jsonEncode({'shares': shares}));
      }
      await request.response.close();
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
    final vault = (await tester.runAsync<Vault?>(() => Vault.open(store)))!;
    await tester.runAsync(() async {
      final info = await vault.keys.sealShareInfo(
        'a',
        jsonEncode({'secret': 'c2VjcmV0', 'path': 'Photos', 'folder': true}),
      );
      shares.addAll([
        {'shareId': 'a', 'info': info, 'createdAt': 2, 'expiresAt': null},
        {'shareId': 'b', 'info': info, 'createdAt': 1, 'expiresAt': 4102444800000},
      ]);
    });

    Future<void> waitFor(Finder finder, {bool gone = false}) async {
      for (var i = 0; i < 100 && finder.evaluate().isEmpty != gone; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(finder, gone ? findsNothing : findsWidgets);
    }

    await tester.pumpWidget(MaterialApp(home: SharesPage(vault: vault)));
    await waitFor(find.text('Photos'));
    expect(find.text('Works until you withdraw it'), findsOneWidget);
    // The server put the note of one link under another: it is not believed, but the link can be withdrawn.
    expect(find.text('Unknown'), findsOneWidget);
    expect(find.byTooltip('Copy link'), findsOneWidget);

    await tester.tap(find.byTooltip('Withdraw').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Withdraw'));
    await waitFor(find.text('Unknown'), gone: true);
    await waitFor(find.text('Photos'));
    expect(shares.map((share) => share['shareId']), ['a']);

    // Ends the timers of idle connections.
    vault.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
