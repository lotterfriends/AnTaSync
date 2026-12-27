import 'dart:convert';
import 'dart:io';

import 'package:antasync/background.dart';
import 'package:antasync/controller.dart';
import 'package:antasync/desktop.dart';
import 'package:antasync/links.dart';
import 'package:antasync/main.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';

/// Runs on an emulator against a real server on the host. See tool/test_android.sh.
const _server = String.fromEnvironment('SERVER', defaultValue: 'http://10.0.2.2:8484');
const _setupToken = String.fromEnvironment('SETUP_TOKEN');

Future<void> _eventually(String what, Future<bool> Function() check) async {
  final end = DateTime.now().add(const Duration(minutes: 2));
  while (!await check()) {
    if (DateTime.now().isAfter(end)) fail('Timed out: $what');
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('syncs the shared storage, in the foreground and in the background', (tester) async {
    await tester.runAsync(() async {
      // The script grants it from outside, because the system dialog is not part of the app.
      await _eventually('storage permission', () => Permission.manageExternalStorage.isGranted);

      final phoneStore = await openConfigStore();
      final shared = Directory('/storage/emulated/0/AnTaSyncTest');
      final other = Directory.systemTemp.createTempSync('other');
      addTearDown(() {
        if (shared.existsSync()) shared.deleteSync(recursive: true);
        phoneStore.delete();
      });

      final pc = await Vault.create(
        ConfigStore(p.join(other.path, 'config')),
        server: Uri.parse(_server),
        setupToken: _setupToken,
        deviceName: 'PC',
        folder: p.join(other.path, 'files'),
      );
      final phone = await Vault.join(
        phoneStore,
        code: (await pc.createPairingCode()).code,
        deviceName: 'Phone',
        folder: shared.path,
      );
      File pcFile(String name) => File(p.join(pc.config.folder, name));
      File phoneFile(String name) => File(p.join(shared.path, name));

      Future<SyncReport> sync(Vault vault) async {
        final engine = vault.engine();
        try {
          return await engine.sync();
        } finally {
          engine.close();
        }
      }

      pcFile('Folder/Grüße 😀.txt')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('from the PC');
      pcFile('large.bin').writeAsBytesSync(List.filled(9 * 1024 * 1024, 7));
      await sync(pc);
      expect((await sync(phone)).issues, isEmpty);
      expect(phoneFile('Folder/Grüße 😀.txt').readAsStringSync(), 'from the PC');
      expect(phoneFile('large.bin').lengthSync(), 9 * 1024 * 1024);

      phoneFile('phone.txt').writeAsStringSync('from the phone');
      expect((await sync(phone)).uploaded, 1);
      expect((await sync(phone)).uploaded, 0, reason: 'must come to rest on this file system');

      // The shared storage ignores case, so only one of these can exist there.
      pcFile('Case.txt').writeAsStringSync('1');
      pcFile('case.txt').writeAsStringSync('2');
      await sync(pc);
      expect((await sync(phone)).issues.single.kind, IssueKind.caseCollision);
      pcFile('case.txt').deleteSync();
      await sync(pc);
      expect((await sync(phone)).issues, isEmpty);

      await initBackgroundSync();
      pcFile('background.txt').writeAsStringSync('x');
      await sync(pc);
      await scheduleImmediateSync(false);
      await _eventually('background sync', () async => phoneFile('background.txt').existsSync());
      await cancelBackgroundSync();
    });

    final controller = AppController(await openConfigStore());
    await tester.runAsync(controller.init);
    final links = AppLinks();
    await tester.runAsync(links.init);
    await tester.pumpWidget(AnTaSyncApp(controller: controller, links: links));
    await tester.runAsync(() => _eventually('sync in the app', () async => controller.status.phase == SyncPhase.idle));
    await tester.pump();
    expect(find.byTooltip('Everything is up to date'), findsOneWidget);
    await tester.runAsync(() => controller.leave());
    await tester.pump();
    expect(find.text('Set up AnTaSync'), findsOneWidget);

    final wish = File('/storage/emulated/0/AnTaSyncLink');
    addTearDown(() => wish.existsSync() ? wish.deleteSync() : null);
    await tester.runAsync(() async {
      wish.createSync();
      await _eventually('the link of an invitation', () async {
        await tester.pump();
        return find.text('ABCDE-FGHIJ-KLMNO-PQRST').evaluate().isNotEmpty;
      });
    });
    expect(find.text('https://sync.example.org'), findsOneWidget);

    // Last, because the other app covers this one.
    final shared = Directory('/storage/emulated/0/AnTaSyncOpen')..createSync();
    addTearDown(() => shared.deleteSync(recursive: true));
    final unknown = File(p.join(shared.path, 'x.antasync-unknown'))..writeAsStringSync('x');
    final picture = File(p.join(shared.path, 'Grüße 1.png'))
      ..writeAsBytesSync(
        base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='),
      );
    await tester.runAsync(() async {
      await expectLater(openWithSystem(unknown.path), throwsA(isA<NoAppException>()));
      await openWithSystem(picture.path);
      await _eventually(
        'the app for pictures',
        () async => WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed,
      );
    });
  }, timeout: const Timeout(Duration(minutes: 8)));
}
