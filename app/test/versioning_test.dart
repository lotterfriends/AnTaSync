import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync/controller.dart';
import 'package:antasync/versions_page.dart';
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
  testWidgets('older versions of a file can be turned off', (tester) async {
    final home = Directory.systemTemp.createTempSync('antasync-versioning-');
    addTearDown(() => home.deleteSync(recursive: true));
    // The tests of Flutter replace HTTP by a client that refuses everything.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);

    final versions = <Map<String, Object?>>[];
    final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final body = await utf8.decodeStream(request);
      Object answer = {'versions': versions};
      if (request.method == 'PUT') {
        final commit = jsonDecode(body) as Map<String, Object?>;
        versions
          ..clear()
          ..add({'rev': 3, 'meta': commit['meta'], 'createdAt': 3});
        answer = {'rev': 3, 'seq': 3, 'versioned': commit['versioned']};
      } else if (!request.uri.path.endsWith('/history')) {
        answer = {'seq': 2, ...versions.first};
      }
      request.response.write(jsonEncode(answer));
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
    final controller = _Controller(store);
    controller.vault = await tester.runAsync<Vault?>(() => Vault.open(store));
    await tester.runAsync(() async {
      final keys = controller.vault!.keys;
      final fileId = await keys.fileId('log');
      const manifest = Manifest(path: 'log', size: 0, modifiedMs: 0, chunks: [], device: 'PC');
      for (final rev in [2, 1]) {
        versions.add({'rev': rev, 'meta': await keys.sealMeta(fileId, rev, manifest.toJson()), 'createdAt': rev});
      }
    });

    Future<void> waitFor(bool Function() condition) async {
      for (var i = 0; i < 100 && !condition(); i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(condition(), isTrue);
    }

    bool? switched() => tester.widgetList<SwitchListTile>(find.byType(SwitchListTile)).firstOrNull?.value;

    await tester.pumpWidget(
      MaterialApp(
        home: HistoryPage(controller: controller, path: 'log'),
      ),
    );
    await waitFor(() => switched() ?? false);
    expect(find.text('Restore'), findsOneWidget);
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(switched(), isTrue);

    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete older versions'));
    await waitFor(() => switched() == false);
    expect(find.text('Restore'), findsNothing);
    expect(controller.syncs, 1);

    // Ends the timers of idle connections.
    controller.vault!.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
