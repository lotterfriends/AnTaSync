import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync/controller.dart';
import 'package:antasync/home_page.dart';
import 'package:antasync/installer.dart';
import 'package:antasync/release.dart';
import 'package:antasync/update_tiles.dart';
import 'package:antasync/updates.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// What GitHub answers, shortened.
Map<String, Object?> _release(String tag, {List<PackageKind> kinds = PackageKind.values, Object? digest}) => {
  'tag_name': tag,
  'assets': [
    {'name': 'antasync-server.cjs', 'size': 5, 'digest': 'sha256:${'00' * 32}'},
    for (final kind in kinds)
      {
        'name': kind.file,
        'size': 1000 + kind.index,
        'digest': digest ?? 'sha256:${'cd' * 32}',
        'browser_download_url': 'https://example.org/${kind.file}',
      },
  ],
};

/// An installation without network and files.
class _Installer extends Installer {
  _Installer(super.kind) : super.of();

  Object? latest = _release('v0.4.0');
  final calls = <String>[];
  void Function()? whileInstalling;

  @override
  Future<Object?> fetchLatest([Uri? url]) async {
    calls.add('fetch');
    return latest ?? (throw UpdateException('GitHub cannot be reached.'));
  }

  @override
  Future<String> download(ReleasePackage package, void Function(double) onProgress, {Uri? from}) async {
    calls.add('download ${package.version}');
    onProgress(0.5);
    return 'file';
  }

  @override
  Future<void> install(String path) async {
    calls.add('install');
    whileInstalling?.call();
  }

  @override
  Future<void> restart(String path) async => calls.add('restart');

  @override
  Future<void> cleanUp() async => calls.add('clean up');

  @override
  Future<void> openInBrowser(ReleasePackage package) async => calls.add('open ${package.url}');
}

class _Controller extends AppController {
  _Controller(super.store, this.calls);

  late Updates current;

  @override
  Updates get updates => current;

  final List<String> calls;

  @override
  Future<bool> mayQuit() async => await confirmQuit?.call() ?? true;

  @override
  Future<void> quit() async => calls.add('quit');
}

void main() {
  late Directory home;
  setUp(() => home = Directory.systemTemp.createTempSync('antasync-updates-'));
  tearDown(() => home.deleteSync(recursive: true));

  group('a release', () {
    test('has a package for each installation, always from the project', () {
      final package = ReleasePackage.find(_release('v1.10.0'), PackageKind.deb)!;
      expect(package.version, '1.10.0');
      expect(package.size, 1000 + PackageKind.deb.index);
      expect(
        '${package.url}',
        'https://github.com/lotterfriends/AnTaSync/releases/download/v1.10.0/antasync-linux-x86_64.deb',
      );
      expect(package.isNewerThan('1.9.3+77'), isTrue);
      expect(package.isNewerThan('1.10.0'), isFalse);
      expect(package.isNewerThan('2.0.0'), isFalse);

      final saved = ReleasePackage.fromJson(jsonDecode(jsonEncode(package.toJson())), PackageKind.deb)!;
      expect(
        (saved.version, saved.size, saved.sha256, saved.url),
        (package.version, package.size, package.sha256, package.url),
      );
    });

    test('is not taken for one of another kind of installation', () {
      final saved = ReleasePackage.find(_release('v1.0.0'), PackageKind.deb)!.toJson();
      expect(ReleasePackage.fromJson(saved, PackageKind.deb), isNotNull);
      expect(ReleasePackage.fromJson(saved, PackageKind.appImage), isNull);
    });

    test('without a package that can be checked is none', () {
      ReleasePackage? find(Object? release) => ReleasePackage.find(release, PackageKind.apk);
      expect(find(_release('v1.0.0', kinds: [PackageKind.deb])), isNull);
      expect(find(_release('v1.0.0', digest: 'sha256:abc')), isNull);
      expect(find(_release('v1.0.0', digest: 5)), isNull);
      expect(find(_release('v1.0.0/../../../other')), isNull);
      expect(find(_release('nightly')), isNull);
      expect(find({'message': 'Not Found'}), isNull);
      expect(find(null), isNull);
    });
  });

  group('the installer', () {
    late HttpServer server;
    late List<int> served;
    var requests = 0;
    setUp(() async {
      // The tests of Flutter replace HTTP by a client that refuses everything.
      final overrides = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = overrides);
      served = List.generate(300000, (i) => i % 251);
      requests = 0;
      server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) async {
        requests++;
        if (request.uri.path != '/file') request.response.statusCode = 404;
        request.response.add(served);
        await request.response.close();
      });
    });
    tearDown(() => server.close(force: true));

    test('only keeps a download that is the file of the release', () async {
      final installer = Installer.of(PackageKind.tar);
      addTearDown(installer.cleanUp);
      final package = ReleasePackage(
        kind: PackageKind.tar,
        version: '1.0.0',
        size: served.length,
        sha256: '${sha256.convert(served)}',
        url: Uri.parse('http://127.0.0.1:${server.port}/file'),
      );
      final good = served;
      Matcher fails(String part) => throwsA(isA<UpdateException>().having((e) => e.message, 'message', contains(part)));

      served = [...good]..[5] = 77;
      await expectLater(installer.download(package, (_) {}), fails('damaged'));
      served = good.sublist(1);
      await expectLater(installer.download(package, (_) {}), fails('damaged'));
      served = [...good, 1];
      await expectLater(installer.download(package, (_) {}), fails('damaged'));
      await expectLater(
        installer.download(package, (_) {}, from: Uri.parse('http://127.0.0.1:${server.port}/gone')),
        fails('404'),
      );

      served = good;
      final progress = <double>[];
      final path = await installer.download(package, progress.add);
      expect(File(path).readAsBytesSync(), good);
      expect(File(path).parent.listSync(), hasLength(1));
      expect(progress.last, 1);
      expect(requests, 5);
      // Tried again, it is still there.
      expect(await installer.download(package, (_) {}), path);
      expect(requests, 5);
      File(path).writeAsBytesSync([...good]..[7] = 99);
      await installer.download(package, (_) {});
      expect(requests, 6);
    });

    test('goes on with a download that was interrupted', () async {
      final ranges = <String?>[];
      // How much each answer brings before the connection ends.
      final portions = [100000, 0, 0, 50000, 0, 0, 300000];
      var ranged = true;
      final flaky = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(flaky.close);
      flaky.listen((socket) async {
        final request = await socket.map(utf8.decode).firstWhere((text) => text.contains('\r\n\r\n'));
        final range = RegExp(r'range: (bytes=(\d+)-)', caseSensitive: false).firstMatch(request);
        ranges.add(range?[1]);
        final start = ranged ? int.parse(range?[2] ?? '0') : 0;
        final portion = portions.removeAt(0);
        if (portion > 0) {
          final status = start > 0 ? '206 Partial Content' : '200 OK';
          socket
            ..write('HTTP/1.1 $status\r\nContent-Length: ${served.length - start}\r\n\r\n')
            ..add(served.skip(start).take(portion).toList());
          await socket.flush();
        }
        await socket.close();
        socket.destroy();
      });
      final from = Uri.parse('http://127.0.0.1:${flaky.port}/file');
      final installer = Installer.of(PackageKind.tar)..retryDelay = Duration.zero;
      addTearDown(installer.cleanUp);
      final package = ReleasePackage(
        kind: PackageKind.tar,
        version: '1.0.0',
        size: served.length,
        sha256: '${sha256.convert(served)}',
        url: from,
      );
      final path = await installer.download(package, (_) {});
      expect(File(path).readAsBytesSync(), served);
      expect(ranges, [null, for (var i = 0; i < 3; i++) 'bytes=100000-', for (var i = 0; i < 3; i++) 'bytes=150000-']);

      // A server that always begins at the start.
      File(path).deleteSync();
      ranged = false;
      portions.addAll([100000, 300000]);
      expect(File(await installer.download(package, (_) {})).readAsBytesSync(), served);

      File(path).deleteSync();
      portions.addAll([100000, 0, 0, 0]);
      await expectLater(installer.download(package, (_) {}), throwsA(isA<UpdateException>()));
      expect(portions, isEmpty);
      expect(File(path).parent.listSync(), isEmpty);
    });

    test('says what is wrong with GitHub', () async {
      final url = Uri.parse('http://127.0.0.1:${server.port}/file');
      final installer = Installer.of(PackageKind.tar);
      served = utf8.encode('{"tag_name": "v1.0.0"}');
      expect(await installer.fetchLatest(url), {'tag_name': 'v1.0.0'});
      served = utf8.encode('<html>');
      await expectLater(installer.fetchLatest(url), throwsA(isA<UpdateException>()));
      await server.close(force: true);
      await expectLater(installer.fetchLatest(url), throwsA(isA<UpdateException>()));
    });

    test('knows how the app was installed on Linux', () {
      final program = File('${home.path}/data/antasync/app/antasync')..createSync(recursive: true);
      final data = {'XDG_DATA_HOME': '${home.path}/data'};
      expect(Installer.linuxKind(program.resolveSymbolicLinksSync(), data), PackageKind.tar);
      final mount = Directory('${home.path}/mount')..createSync();
      final image = {...data, 'APPIMAGE': '/a.AppImage', 'APPDIR': mount.path};
      expect(Installer.linuxKind('${mount.resolveSymbolicLinksSync()}/antasync', image), PackageKind.appImage);
      expect(Installer.linuxKind('/usr/lib/antasync/app/antasync', data), PackageKind.deb);
      // Started from another program that is an AppImage.
      expect(Installer.linuxKind('/usr/lib/antasync/app/antasync', image), PackageKind.deb);
      expect(Installer.linuxKind(program.resolveSymbolicLinksSync(), image), PackageKind.tar);
      expect(Installer.linuxKind('/src/antasync', image), isNull);
      expect(Installer.linuxKind('/src/app/build/linux/x64/release/bundle/antasync', data), isNull);
      expect(Installer.linuxKind('/src/antasync', {'HOME': home.path}), isNull);
    }, testOn: 'linux');

    test('waits for the end of the app, then installs and starts the new version', () async {
      final log = File('${home.path}/log');
      final old = await Process.start(Platform.isWindows ? 'ping' : 'sleep', [
        if (Platform.isWindows) ...['-n', '4', '127.0.0.1'] else '3',
      ]);
      if (Platform.isWindows) {
        // With quotes and a space, as in the name of a user.
        final folder = Directory('${home.path}\\it\'s Tim’s \$HOME')..createSync();
        final setup = File('${folder.path}\\setup.cmd')..writeAsStringSync('@echo setup %* >> "${log.path}"\r\n');
        final app = File('${folder.path}\\app.cmd')..writeAsStringSync('@echo app >> "${log.path}"\r\n');
        await Installer.startWindowsSetup(setup.path, app.path, old.pid);
      } else {
        final app = File('${home.path}/the app')..writeAsStringSync('#!/bin/sh\necho app >> "${log.path}"\n');
        Process.runSync('chmod', ['+x', app.path]);
        await Installer.startAfter(old.pid, app.path);
      }
      expect(log.existsSync(), isFalse, reason: 'the app is still running');
      await old.exitCode;
      expect(log.existsSync(), isFalse);
      String text() => log.existsSync() ? log.readAsStringSync() : '';
      for (var i = 0; i < 300 && !text().contains('app'); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        [for (final line in LineSplitter.split(text())) line.trim()],
        [if (Platform.isWindows) 'setup /SILENT /SUPPRESSMSGBOXES /NORESTART', 'app'],
      );
    }, timeout: const Timeout(Duration(minutes: 1)));

    // Replaces the installed app, so it only runs where that is wanted. See .github/workflows/ci.yml.
    final setup = Platform.environment['ANTASYNC_TEST_SETUP'];
    test(
      'updates the app that is installed on Windows',
      () async {
        final program = '${Platform.environment['LOCALAPPDATA']}\\Programs\\AnTaSync\\antasync.exe';
        final app = await Process.start(program, ['--background']);
        await Installer.startWindowsSetup(setup!, program, app.pid);
        await Future<void>.delayed(const Duration(seconds: 3));
        app.kill();
        await app.exitCode;
        // The installer has to bring it back.
        final part = File('${File(program).parent.path}\\data\\icudtl.dat')..deleteSync();
        bool runs() {
          final list = Process.runSync('tasklist', ['/fi', 'imagename eq antasync.exe']);
          return '${list.stdout}'.contains('antasync.exe');
        }

        for (var i = 0; i < 120 && !(part.existsSync() && runs()); i++) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        expect(part.existsSync(), isTrue);
        expect(runs(), isTrue);
        Process.runSync('taskkill', ['/f', '/im', 'antasync.exe']);
      },
      skip: setup == null,
      timeout: const Timeout(Duration(minutes: 3)),
    );
  });

  group('updates', () {
    late _Installer installer;
    late _Controller controller;
    late Updates updates;
    void create([PackageKind? kind = PackageKind.appImage, String version = '0.3.0']) {
      installer = _Installer(kind);
      controller = _Controller(ConfigStore('${home.path}/config'), installer.calls);
      updates = controller.current = Updates(controller, installer: installer, installedVersion: () async => version);
    }

    setUp(create);

    test('are downloaded, installed and started', () async {
      expect(await updates.check(), isTrue);
      expect(updates.available?.version, '0.4.0');
      final steps = <UpdateStep>{};
      updates.addListener(() => steps.add(updates.step));
      await updates.install();
      expect(installer.calls, ['fetch', 'fetch', 'download 0.4.0', 'install', 'restart', 'quit']);
      expect(steps, {UpdateStep.checking, UpdateStep.none, UpdateStep.downloading, UpdateStep.installing});
    });

    test('are left to the system on Android, and to the user on macOS', () async {
      create(PackageKind.apk);
      await updates.check();
      await updates.install();
      expect(installer.calls, ['fetch', 'fetch', 'download 0.4.0', 'install']);
      create(PackageKind.dmg);
      await updates.check();
      await updates.install();
      expect(installer.calls, [
        'fetch',
        'open https://github.com/lotterfriends/AnTaSync/releases/download/v0.4.0/antasync-macos.dmg',
      ]);
    });

    test('do not cost a text that is not saved', () async {
      create(PackageKind.windowsSetup);
      await updates.check();
      controller.confirmQuit = () async => false;
      await updates.install();
      expect(installer.calls, ['fetch', 'fetch', 'download 0.4.0']);
      expect(updates.busy, isFalse);

      // One that was only begun while the system asked for the password.
      create(PackageKind.deb);
      await updates.check();
      installer.whileInstalling = () => controller.confirmQuit = () async => false;
      await updates.install();
      expect(installer.calls, ['fetch', 'fetch', 'download 0.4.0', 'install']);
      expect(updates.error, contains('start it again'));
    });

    test('are looked up again before the download, but a failure does not stop it', () async {
      await updates.check();
      installer.latest = _release('v0.5.0');
      // An automatic check that has just begun does not get in the way.
      final check = updates.check(silent: true);
      await updates.install();
      expect(await check, isTrue);
      expect(installer.calls, ['fetch', 'fetch', 'download 0.5.0', 'install', 'restart', 'quit']);

      installer.calls.clear();
      installer.latest = null;
      await updates.install();
      expect(installer.calls, contains('download 0.5.0'));
      expect(updates.error, isNull);

      installer.calls.clear();
      installer.latest = _release('v0.3.0');
      await updates.install();
      expect(installer.calls, ['fetch']);
      expect(updates.error, contains('not offered any more'));
    });

    test('are not missed while their packages are being built', () async {
      installer.latest = _release('v0.4.0', kinds: []);
      expect(await updates.check(), isFalse);
      expect(updates.error, contains('0.4.0 is not ready yet'));
      expect(updates.lastCheck, isNull);
      installer.latest = _release('v0.3.0', kinds: []);
      expect(await updates.check(), isTrue);
    });

    testWidgets('wait on Android until the user is back in the app', (tester) async {
      create(PackageKind.apk);
      await updates.check();
      for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      final done = updates.install();
      await tester.pump();
      expect(installer.calls.last, 'download 0.4.0');
      for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await done;
      expect(installer.calls.last, 'install');
    });

    testWidgets('are looked for on Android when the user comes back to the app', (tester) async {
      create(PackageKind.apk);
      installer.latest = _release('v0.3.0');
      await updates.start();
      installer.calls.clear();
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      expect(installer.calls, ['fetch']);
      updates.dispose();
    });

    test('are remembered until they are installed', () async {
      await updates.check();
      create();
      await updates.start();
      expect(updates.available?.version, '0.4.0');
      expect(installer.calls, isEmpty, reason: 'the download may still be of use');
      updates.dispose();
      create(PackageKind.appImage, '0.4.0');
      await updates.start();
      expect(updates.available, isNull);
      expect(installer.calls, ['clean up']);
      expect(updates.lastCheck, isNull, reason: 'there may be an even newer one');
      updates.dispose();
    });

    test('are looked for twice a day, unless turned off', () async {
      Future<int> asked() async {
        installer.calls.clear();
        updates.checkIfDue();
        await pumpEventQueue();
        return installer.calls.length;
      }

      installer.latest = null;
      expect(await asked(), 1);
      expect(updates.error, isNull, reason: 'the user has not asked');
      expect(await asked(), 1, reason: 'it did not work the last time');
      installer.latest = _release('v0.3.0');
      expect(await asked(), 1);
      expect(updates.available, isNull);
      expect(await asked(), 0);
      controller.saveSetting('lastUpdateCheck', 0);
      updates.automatic = false;
      expect(await asked(), 0);
      updates.automatic = true;
      expect(await asked(), 1);
      updates.dispose();
    });

    testWidgets('are shown, and installed after a question', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                UpdateCard(updates: updates),
                UpdateTiles(updates: updates),
              ],
            ),
          ),
        ),
      );
      final latest = installer.latest;
      installer.latest = null;
      await tester.tap(find.text('Look for updates'));
      await tester.pumpAndSettle();
      expect(find.text('GitHub cannot be reached.'), findsOneWidget);

      installer.latest = latest;
      await tester.tap(find.text('Look for updates'));
      await tester.pumpAndSettle();
      expect(find.text('AnTaSync 0.4.0 is available'), findsOneWidget);
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(installer.calls, ['fetch', 'fetch']);
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install').last);
      await tester.pumpAndSettle();
      expect(installer.calls.last, 'quit');
    });

    testWidgets('are announced once, when the files can be seen', (tester) async {
      final store = ConfigStore('${home.path}/config')
        ..save(
          DeviceConfig(
            server: Uri.parse('http://127.0.0.1:9'),
            masterKey: Uint8List(32),
            deviceId: 'device',
            token: 'token',
            deviceName: 'PC',
            folder: (Directory('${home.path}/files')..createSync()).path,
          ),
        );
      controller.vault = await tester.runAsync<Vault?>(() => Vault.open(store));
      await tester.pumpWidget(MaterialApp(home: HomePage(controller: controller)));
      final navigator = tester.state<NavigatorState>(find.byType(Navigator));
      unawaited(navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('A text')))));
      await tester.pumpAndSettle();
      final message = find.text('AnTaSync 0.4.0 is available.');
      await updates.check();
      await tester.pumpAndSettle();
      expect(message, findsNothing, reason: 'another page is on top');

      navigator.pop();
      await tester.pumpAndSettle();
      expect(message, findsOneWidget);
      await tester.tap(find.text('Show'));
      await tester.pumpAndSettle();
      expect(message, findsNothing);
      expect(find.text('AnTaSync 0.4.0 is available'), findsOneWidget);
      await updates.check();
      await tester.pumpAndSettle();
      expect(message, findsNothing);

      controller.vault!.close();
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(minutes: 1));
    });

    testWidgets('are not offered to an app that was just built', (tester) async {
      create(null);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: UpdateTiles(updates: updates)),
        ),
      );
      await updates.start();
      await tester.pump();
      expect(find.text('Installed version'), findsOneWidget);
      expect(find.text('0.3.0'), findsOneWidget);
      expect(find.byType(ListTile), findsOneWidget);
      expect(await updates.check(), isFalse);
    });
  });
}
