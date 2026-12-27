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

/// Knows one version of each file.
class _Vault implements Vault {
  List<Manifest> known = const [];
  int loads = 0;
  bool isOffline = false;

  @override
  List<Manifest> knownFiles() => known;

  @override
  Future<List<Manifest>> loadKnownFiles() async => known;

  @override
  Manifest? knownFile(String path) => known.where((file) => file.path == path).firstOrNull;

  @override
  Future<FileHistory> history(String path) async {
    loads++;
    if (isOffline) throw OfflineException('');
    return (
      versions: [for (final manifest in known) (rev: 1, manifest: manifest, createdAt: DateTime(2026), path: path)],
      versioned: true,
    );
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('deleted files and versions appear while the pages are open', (tester) async {
    final home = Directory.systemTemp.createTempSync('antasync-news-');
    addTearDown(() => home.deleteSync(recursive: true));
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
    final vault = _Vault();
    final controller = _Controller(store)..vault = vault;
    Future<void> sync(Manifest manifest) async {
      vault.known = [manifest];
      controller
        ..status = const SyncStatus(SyncPhase.idle)
        ..notifyListeners();
      await tester.pump();
      await tester.pump();
    }

    const letter = Manifest(path: 'letter', size: 1, modifiedMs: 1, chunks: ['a'], device: 'PC');
    const gone = Manifest.deletion(path: 'letter', modifiedMs: 2, device: 'Phone');
    await tester.pumpWidget(MaterialApp(home: FilesPage(controller: controller, onlyDeleted: true)));
    expect(find.text('No files'), findsOneWidget);
    await sync(gone);
    expect(find.text('Deleted by Phone'), findsOneWidget);

    vault.known = [letter];
    await tester.pumpWidget(
      MaterialApp(
        home: HistoryPage(controller: controller, path: 'letter'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('PC, current'), findsOneWidget);
    await sync(letter);
    expect(vault.loads, 1, reason: 'nothing new');
    await sync(gone);
    expect(vault.loads, 2);
    expect(find.textContaining('Phone, current'), findsOneWidget);
    vault.isOffline = true;
    await sync(letter);
    expect(find.textContaining('Phone, current'), findsOneWidget);
    vault.isOffline = false;
    await tester.pump(const Duration(seconds: 10));
    await tester.pump();
    expect(find.textContaining('PC, current'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('older versions of a file can be turned off', (tester) async {
    final home = Directory.systemTemp.createTempSync('antasync-versioning-');
    addTearDown(() => home.deleteSync(recursive: true));
    // The tests of Flutter replace HTTP by a client that refuses everything.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);

    var versioned = true;
    final versions = <Map<String, Object?>>[];
    final server = (await tester.runAsync(() => HttpServer.bind('127.0.0.1', 0)))!;
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      final body = await utf8.decodeStream(request);
      if (request.method == 'PUT' && request.uri.path.endsWith('/versioned')) {
        versioned = (jsonDecode(body) as Map<String, Object?>)['versioned']! as bool;
        versions.removeLast();
        request.response.statusCode = 204;
      } else {
        request.response.write(jsonEncode({'versions': versions, 'versioned': versioned}));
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
    await tester.tap(find.text('Delete and stop keeping older versions'));
    await waitFor(() => switched() == false);
    expect(find.text('Restore'), findsNothing);
    expect(controller.syncs, 1);

    // Ends the timers of idle connections.
    controller.vault!.close();
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
