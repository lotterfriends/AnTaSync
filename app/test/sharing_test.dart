import 'dart:convert';
import 'dart:io';

import 'package:antasync/controller.dart';
import 'package:antasync/links.dart';
import 'package:antasync/main.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Syncs only when the test says so.
class _Controller extends AppController {
  _Controller(super.store);

  @override
  void syncNow({bool allowMassDeletion = false}) {}

  Future<void> stop() => leave(force: true);

  /// Over a connection of its own: one that the interface has opened stands still while the test is in runAsync.
  Future<List<SharedFolder>> folders() async {
    final own = (await Vault.open(store))!;
    try {
      return await own.sharing.list();
    } finally {
      own.close();
    }
  }

  Future<void> sync() async {
    final engine = vault!.engine();
    try {
      await engine.sync();
    } finally {
      engine.close();
    }
  }
}

final _node = Platform.environment['NODE'] ?? 'node';

void main() {
  testWidgets('a folder is shared by link and by email', (tester) async {
    tester.view.physicalSize = const Size(1000, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final home = Directory.systemTemp.createTempSync('antasync-sharing-');
    addTearDown(() => home.deleteSync(recursive: true));
    // The tests of Flutter replace HTTP by a client that refuses everything.
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);

    late final Uri url;
    final server = (await tester.runAsync(() async {
      final socket = await ServerSocket.bind('127.0.0.1', 0);
      url = Uri.parse('http://127.0.0.1:${socket.port}');
      await socket.close();
      final process = await Process.start(
        _node,
        [File('../server/src/main.ts').absolute.path],
        environment: {
          'ANTASYNC_DATA': '${home.path}/server',
          'ANTASYNC_PORT': '${url.port}',
          'ANTASYNC_SETUP_TOKEN': 'setup-token-for-the-tests',
        },
      );
      await process.stdout.transform(utf8.decoder).firstWhere((text) => text.contains('listening'));
      return process;
    }))!;
    addTearDown(() async {
      server.kill(ProcessSignal.sigkill);
      // Windows does not delete its files while it is still running.
      await server.exitCode;
    });

    Future<_Controller> user(String name) async {
      final store = ConfigStore('${home.path}/$name/config');
      final controller = _Controller(store);
      await tester.runAsync(() async {
        controller.vault = await Vault.create(
          store,
          server: url,
          setupToken: 'setup-token-for-the-tests',
          deviceName: 'PC',
          folder: '${home.path}/$name/files',
        );
      });
      return controller;
    }

    Future<void> waitFor(Finder finder) async {
      for (var i = 0; i < 200 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pump(const Duration(seconds: 1));
      expect(finder, findsWidgets);
    }

    Future<void> tap(Finder finder) async {
      await waitFor(finder);
      await tester.tap(finder);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    final anna = await user('anna');
    File('${home.path}/anna/files/Trip/plan.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('one');
    await tester.runAsync(anna.sync);
    await tester.pumpWidget(AnTaSyncApp(key: UniqueKey(), controller: anna));
    await tap(find.byTooltip('Actions'));
    await tap(find.text('Share'));
    await tester.enterText(find.byType(EditableText).last, 'Anna');
    await tester.pump();
    await tap(find.text('Share').last);
    await waitFor(find.text('Anna (you)'));
    await tap(find.text('Create a link'));
    await tap(find.text('One week'));
    final link = find.textContaining('/folder/#');
    await waitFor(link);
    final text = tester.widget<EditableText>(link.last).controller.text;
    await tap(find.text('Close'));
    await tester.runAsync(anna.sync);

    // Ben opens the link with the app.
    final ben = await user('ben');
    await tester.pumpWidget(AnTaSyncApp(key: UniqueKey(), controller: ben, links: AppLinks('antasync:$text')));
    await waitFor(find.text('Folder “Trip”'));
    await tester.enterText(find.byType(EditableText).last, 'Ben');
    await tap(find.text('Accept'));
    await waitFor(find.textContaining('will be among your files'));
    await tester.runAsync(ben.sync);
    expect(File('${home.path}/ben/files/Trip/plan.txt').readAsStringSync(), 'one');

    // The server of the test sends no mail, so the invitation goes into its database directly.
    final token = 'm' * 43;
    final id = (await tester.runAsync(anna.folders))!.single.id;
    final added = await tester.runAsync(
      () => Process.run(_node, [
        '-e',
        "const { DatabaseSync } = require('node:sqlite'); const { createHash } = require('node:crypto');"
            'const [path, id, token] = process.argv.slice(1);'
            "new DatabaseSync(path).prepare(`INSERT INTO folder_invites VALUES ('i', ?, ?, '', 'cleo@example.org', 1, ?)`)"
            ".run(id, createHash('sha256').update(token).digest('hex'), Date.now() + 1e6);",
        '${home.path}/server/antasync.db',
        id,
        token,
      ]),
    );
    expect(added!.exitCode, 0, reason: '${added.stderr}');
    final cleo = await user('cleo');
    await tester.pumpWidget(AnTaSyncApp(key: UniqueKey(), controller: cleo, links: AppLinks('$url/folder/#m.$token')));
    await waitFor(find.text('Someone wants to share a folder with you.'));
    await tester.enterText(find.byType(EditableText).last, 'Cleo');
    await tap(find.text('Accept'));
    await waitFor(find.textContaining('Tell them this number'));
    final code = (await tester.runAsync(cleo.folders))!.single.code!;
    expect(find.text(code), findsOneWidget);

    await tester.pumpWidget(AnTaSyncApp(key: UniqueKey(), controller: anna));
    await tap(find.byTooltip('Actions'));
    await tap(find.text('Shared with …'));
    await tap(find.text('Let in'));
    expect(find.text(code), findsOneWidget);
    await tap(find.text('It is the same'));
    // Her name comes with her next sync.
    await waitFor(find.text('cleo@example.org'));
    expect(find.text('Let in'), findsNothing);
    await tester.runAsync(cleo.sync);
    expect(File('${home.path}/cleo/files/Trip/plan.txt').readAsStringSync(), 'one');

    // The operator locks Anna. Ben can still leave the folder, though the server refuses to show who is in it.
    final locked = await tester.runAsync(
      () => Process.run(_node, [
        '-e',
        "const { DatabaseSync } = require('node:sqlite'); const [path, id] = process.argv.slice(1);"
            "new DatabaseSync(path).prepare('UPDATE vaults SET approved = 0 WHERE id = ?').run(id);",
        '${home.path}/server/antasync.db',
        anna.vault!.keys.vaultId,
      ]),
    );
    expect(locked!.exitCode, 0, reason: '${locked.stderr}');
    await tester.pumpWidget(AnTaSyncApp(key: UniqueKey(), controller: ben));
    await tap(find.byTooltip('Actions'));
    await tap(find.text('Shared with …'));
    await waitFor(find.textContaining('You have no access'));
    await tap(find.text('Leave this folder'));
    await tap(find.text('Leave'));
    await tap(find.text('Leave anyway'));
    await waitFor(find.byTooltip('Actions'));
    expect(find.text('Leave this folder'), findsNothing);
    expect(await tester.runAsync(ben.folders), isEmpty);
    // Leaving has started the real sync.
    await tester.runAsync(ben.stop);

    // Ends the timers of idle connections.
    for (final user in [anna, cleo]) {
      user.vault!.close();
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 1));
  });
}
