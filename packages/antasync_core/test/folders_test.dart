import 'dart:convert';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late TestServer server;
  setUpAll(() async => server = await TestServer.start());
  tearDownAll(() async {
    await server.stop();
    server.dataDir.deleteSync(recursive: true);
  });

  /// Everything but the markers of the shared folders.
  Map<String, String> files(TestDevice device) =>
      device.contents..removeWhere((path, _) => path.endsWith(folderMarker));

  /// Anna shares `Trip` with Ben, by link.
  Future<({TestDevice anna, TestDevice ben, String id})> shared({Map<String, String>? content}) async {
    final anna = await TestDevice.first(server, 'Anna');
    final ben = await TestDevice.first(server, 'Ben');
    (content ?? {'Trip/plan.txt': 'one', 'Trip/pictures/a.txt': 'a', 'private.txt': 'secret'}).forEach(anna.write);
    await anna.sync();
    final id = await anna.vault.sharing.share('Trip', me: 'Anna');
    await anna.sync();
    final link = await anna.vault.sharing.createLink(id, days: 7);
    final offer = await ben.vault.sharing.open(FolderLink.tryParse('$link')!);
    expect(offer.name, 'Trip');
    expect(await ben.vault.sharing.accept(offer, me: 'Ben'), isNull);
    await ben.sync();
    return (anna: anna, ben: ben, id: id);
  }

  test('two users edit the same folder, and nothing else is shared', () async {
    final (:anna, :ben, :id) = await shared();
    expect(files(ben), {'Trip/plan.txt': 'one', 'Trip/pictures/a.txt': 'a'});

    ben.write('Trip/plan.txt', 'two');
    ben.write('Trip/new.txt', 'from Ben');
    ben.write('mine.txt', 'private');
    ben.delete('Trip/pictures/a.txt');
    await ben.sync();
    await anna.sync();
    expect(files(anna), {'Trip/plan.txt': 'two', 'Trip/new.txt': 'from Ben', 'private.txt': 'secret'});

    final (:members, :invites) = await anna.vault.sharing.members(id);
    expect([for (final m in members) (m.name, m.owner, m.isThis)], [('Anna', true, true), ('Ben', false, false)]);
    expect(invites, hasLength(1));
    final idle = await anna.sync();
    expect([idle.uploaded, idle.downloaded, idle.deleted, idle.issues], [0, 0, 0, isEmpty]);
  });

  test('changes on both sides keep both versions', () async {
    final (:anna, :ben, id: _) = await shared();
    anna.write('Trip/plan.txt', 'Anna');
    ben.write('Trip/plan.txt', 'Ben');
    await anna.sync();
    final report = await ben.sync();
    expect(report.conflicts.single, startsWith('Trip/plan (conflict Ben '));
    await anna.sync();
    expect(files(anna)[report.conflicts.single], 'Ben');
    expect(files(anna)['Trip/plan.txt'], 'Anna');
  });

  test('every device of both users gets the folder, and it is not uploaded twice', () async {
    final anna = await TestDevice.first(server, 'Anna');
    final phone = await anna.pair('Anna phone');
    final late = await anna.pair('Anna tablet');
    anna.write('Trip/plan.txt', 'x' * 100000);
    await anna.sync();
    await phone.sync();
    final before = (await anna.vault.usage()).used;
    phone.write('Trip/from phone.txt', 'not synced yet');
    await anna.vault.sharing.share('Trip', me: 'Anna');
    await anna.sync();
    await phone.sync();
    await late.sync();
    await anna.sync();
    final expected = {'Trip/plan.txt': 'x' * 100000, 'Trip/from phone.txt': 'not synced yet'};
    for (final device in [anna, phone, late]) {
      expect(files(device), expected, reason: device.vault.config.deviceName);
    }
    expect((await anna.vault.usage()).used, lessThan(before * 1.5));
  });

  test('someone invited by email gets in when the owner agrees', () async {
    final (:anna, ben: _, :id) = await shared();
    final cleo = await TestDevice.first(server, 'Cleo');
    // This server sends no mail, so the invitation goes into its database directly.
    final token = base64Url.encode(List.generate(32, (i) => i)).replaceAll('=', '');
    await server.addEmailInvite(id, token, 'cleo@example.org');
    final offer = await cleo.vault.sharing.open(FolderLink.tryParse('${server.url}/folder/#m.$token')!);
    expect(offer.name, isNull);
    final code = await cleo.vault.sharing.accept(offer, me: 'Cleo');
    await cleo.sync();
    expect(files(cleo), isEmpty);
    expect((await cleo.vault.sharing.list()).single.code, code);

    expect((await anna.sync()).requests, ['Trip']);
    final waiting = (await anna.vault.sharing.members(id)).members.singleWhere((m) => !m.active);
    expect((waiting.email, waiting.code), ('cleo@example.org', code));
    await anna.vault.sharing.admit(id, waiting);
    expect((await anna.sync()).requests, isEmpty);
    await cleo.sync();
    expect(files(cleo), {'Trip/plan.txt': 'one', 'Trip/pictures/a.txt': 'a'});
    final names = [for (final m in (await anna.vault.sharing.members(id)).members) m.name];
    expect(names, unorderedEquals(['Anna', 'Ben', 'Cleo']));
  });

  test('a folder can be renamed and moved, without a change for the others', () async {
    final (:anna, :ben, id: _) = await shared();
    final phone = await ben.pair('Ben phone');
    await phone.sync();
    Directory(ben.file('Holidays').path).createSync();
    ben.rename('Trip', 'Holidays/Rome');
    ben.write('Holidays/Rome/plan.txt', 'from Rome');
    final moved = await ben.sync();
    expect(moved.deleted, 0);
    await phone.sync();
    await anna.sync();
    expect(files(phone), {'Holidays/Rome/plan.txt': 'from Rome', 'Holidays/Rome/pictures/a.txt': 'a'});
    expect(files(anna)['Trip/plan.txt'], 'from Rome');
  });

  test('a folder with the same name stays private', () async {
    final anna = await TestDevice.first(server, 'Anna');
    final ben = await TestDevice.first(server, 'Ben');
    anna.write('Trip/plan.txt', 'Anna');
    ben.write('Trip/plan.txt', 'Ben');
    await ben.sync();
    final id = await anna.vault.sharing.share('Trip', me: 'Anna');
    await anna.sync();
    final offer = await ben.vault.sharing.open(await anna.vault.sharing.createLink(id, days: 1));
    await ben.vault.sharing.accept(offer, me: 'Ben');
    await ben.sync();
    await ben.sync();
    await anna.sync();
    expect(files(ben), {'Trip/plan.txt': 'Ben', 'Trip (2)/plan.txt': 'Anna'});
    expect(files(anna), {'Trip/plan.txt': 'Anna'});
  });

  test('whoever was removed keeps the files, but gets nothing new', () async {
    final (:anna, :ben, :id) = await shared();
    final link = await anna.vault.sharing.createLink(id, days: 7);
    final member = (await anna.vault.sharing.members(id)).members.singleWhere((m) => m.name == 'Ben');
    await anna.vault.sharing.removeMember(id, member.id);
    anna.write('Trip/plan.txt', 'only for Anna');
    await anna.sync();
    ben.write('Trip/later.txt', 'only for Ben');
    await ben.sync();
    await anna.sync();
    expect(files(ben), {'Trip/plan.txt': 'one', 'Trip/pictures/a.txt': 'a', 'Trip/later.txt': 'only for Ben'});
    expect(files(anna).keys, isNot(contains('Trip/later.txt')));
    // They are normal files of his vault now, and the old link does not let him in again.
    final phone = await ben.pair('Ben phone');
    await phone.sync();
    expect(files(phone), files(ben));
    await expectLater(ben.vault.sharing.open(link), throwsA(isA<ApiException>()));
  });

  test('when the owner ends the sharing, everyone keeps the files', () async {
    final (:anna, :ben, :id) = await shared();
    final phone = await anna.pair('Anna phone');
    await phone.sync();
    await anna.vault.sharing.leave(id);
    for (final device in [anna, ben, phone]) {
      await device.sync();
    }
    expect(files(anna), {'Trip/plan.txt': 'one', 'Trip/pictures/a.txt': 'a', 'private.txt': 'secret'});
    expect(files(phone), files(anna));
    expect(files(ben), {'Trip/plan.txt': 'one', 'Trip/pictures/a.txt': 'a'});
    expect(anna.contents.keys.where((path) => path.endsWith(folderMarker)), isEmpty);
    anna.write('Trip/plan.txt', 'private again');
    await anna.sync();
    await phone.sync();
    await ben.sync();
    expect(files(phone)['Trip/plan.txt'], 'private again');
    expect(files(ben)['Trip/plan.txt'], 'one');
  });

  test('deleting the whole folder deletes nothing for the others', () async {
    final (:anna, :ben, :id) = await shared();
    Directory(ben.file('Trip').path).deleteSync(recursive: true);
    final report = await ben.sync();
    expect(report.issues.single.kind, IssueKind.sharedFolderGone);
    await anna.sync();
    expect(files(anna)['Trip/plan.txt'], 'one');
    ben.vault.sharing.restoreHere(id);
    expect((await ben.sync()).issues, isEmpty);
    expect(files(ben)['Trip/plan.txt'], 'one');
  });

  test('the history, the list of files and "keep no versions" work in a shared folder', () async {
    final (:anna, :ben, id: _) = await shared();
    ben.write('Trip/plan.txt', 'two');
    await ben.sync();
    await anna.sync();
    final history = await anna.vault.history('Trip/plan.txt');
    expect([for (final v in history.versions) v.manifest.device], ['Ben', 'Anna']);
    await anna.vault.restore(history.versions.last);
    expect(anna.read('Trip/plan.txt'), 'one');
    await anna.sync();
    await ben.sync();
    expect(ben.read('Trip/plan.txt'), 'one');
    await ben.vault.setVersioned('Trip/plan.txt', false);
    expect((await anna.vault.history('Trip/plan.txt')).versions, hasLength(1));

    expect([for (final f in anna.vault.knownFiles()) f.path], ['Trip/pictures/a.txt', 'Trip/plan.txt', 'private.txt']);
    expect((await anna.vault.loadKnownFiles()).length, 3);
    expect(anna.vault.knownFile('Trip/pictures/a.txt')?.path, 'pictures/a.txt');
    expect(anna.vault.knownFile('private.txt')?.path, 'private.txt');
    expect(anna.vault.knownFile('Trip'), isNull);
    final entries = anna.vault.files.list('');
    expect([for (final e in entries) (e.path, e.shared)], [('Trip', true), ('private.txt', false)]);
    final inside = anna.vault.files.list('Trip');
    expect(
      [for (final e in inside) (e.path, e.state)],
      [('Trip/pictures', EntryState.synced), ('Trip/plan.txt', EntryState.synced)],
    );
    expect(() => anna.vault.files.delete('Trip'), throwsA(isA<FileOperationException>()));
  });

  test('the search looks into shared folders', () async {
    final (:anna, ben: _, id: _) = await shared();
    anna.write('Trip/Day 1/photo.jpg', '1');
    anna.write('photo.jpg', '1');
    await anna.sync();
    anna.write('Trip/new photo.jpg', '1');
    Future<List<(String, EntryState, bool)>> search(String query) async => [
      for (final e in await anna.vault.files.search(query)) (e.path, e.state, e.shared),
    ];
    expect(await search('photo'), [
      ('photo.jpg', EntryState.synced, false),
      ('Trip/Day 1/photo.jpg', EntryState.synced, false),
      ('Trip/new photo.jpg', EntryState.pending, false),
    ]);
    expect(await search('trip'), [('Trip', EntryState.synced, true)]);
    expect((await search('trip day')).map((e) => e.$1), ['Trip/Day 1']);
  });

  test('a private folder is not shared because it has the same name', () async {
    final (:anna, :ben, id: _) = await shared();
    // Ben syncs another folder, which has a private one with the name of the shared one.
    final next = Directory('${ben.home.path}/Documents');
    File('${next.path}/Trip/diary.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('private');
    final moved = ben.vault.changeFolder(next.path, move: false);
    addTearDown(moved.close);
    final engine = moved.engine();
    await engine.sync();
    await engine.sync();
    engine.close();
    await anna.sync();
    expect(files(anna).keys, isNot(contains('Trip/diary.txt')));
    expect(File('${next.path}/Trip/diary.txt').readAsStringSync(), 'private');
    expect(File('${next.path}/Trip (2)/plan.txt').readAsStringSync(), 'one');

    // The same on a new device of the one who shared the folder.
    final phone = await anna.pair('Anna phone');
    phone.write('Trip/phone.txt', 'private');
    await phone.sync();
    await ben.sync();
    expect(files(phone), {
      'Trip/plan.txt': 'one',
      'Trip/pictures/a.txt': 'a',
      'Trip (2)/phone.txt': 'private',
      'private.txt': 'secret',
    });
    await anna.sync();
    expect(files(anna).keys, contains('Trip (2)/phone.txt'));
  });

  test('a file with a link in its place is kept in the vault', () async {
    final anna = await TestDevice.first(server, 'Anna');
    anna.write('Trip/plan.txt', 'one');
    anna.write('Trip/other.txt', 'two');
    await anna.sync();
    anna.delete('Trip/plan.txt');
    Link(anna.file('Trip/plan.txt').path).createSync('/dev/null');
    await anna.vault.sharing.share('Trip', me: 'Anna');
    expect(
      [for (final issue in (await anna.sync()).issues) (issue.kind, issue.path)],
      [(IssueKind.link, 'Trip/plan.txt')],
    );
    Link(anna.file('Trip/plan.txt').path).deleteSync();
    final phone = await anna.pair('Anna phone');
    await phone.sync();
    expect(files(phone), {'Trip/plan.txt': 'one', 'Trip/other.txt': 'two'});
  }, testOn: '!windows');

  test('the sharing does not end while files are missing here', () async {
    final (:anna, :ben, :id) = await shared();
    ben.write('Trip/big.txt', 'only on the server');
    await ben.sync();
    // Nothing can be written where the file belongs.
    Link(anna.file('Trip/big.txt').path).createSync('/dev/null');
    final incomplete = throwsA(isA<SharingException>().having((e) => e.problem, 'problem', SharingProblem.incomplete));
    await expectLater(anna.vault.leaveFolder(id), incomplete);
    Link(anna.file('Trip/big.txt').path).deleteSync();
    await anna.vault.leaveFolder(id);
    expect(anna.read('Trip/big.txt'), 'only on the server');
    expect(await anna.vault.sharing.list(), isEmpty);
  }, testOn: '!windows');

  test('a folder can move into another one with its old name, and back', () async {
    final (:anna, :ben, id: _) = await shared();
    final phone = await ben.pair('Ben phone');
    await phone.sync();
    ben.rename('Trip', 'between');
    Directory(ben.file('Trip').path).createSync();
    ben.rename('between', 'Trip/2024');
    await ben.sync();
    expect((await phone.sync()).issues, isEmpty);
    expect(files(phone), {'Trip/2024/plan.txt': 'one', 'Trip/2024/pictures/a.txt': 'a'});
    ben.rename('Trip/2024', 'between');
    Directory(ben.file('Trip').path).deleteSync();
    ben.rename('between', 'Trip');
    await ben.sync();
    expect((await phone.sync()).issues, isEmpty);
    expect(files(phone), {'Trip/plan.txt': 'one', 'Trip/pictures/a.txt': 'a'});
    await anna.sync();
    expect(files(anna).keys, contains('Trip/plan.txt'));
  });

  test(
    'a private folder that differs from a shared one only in case is reported where it cannot be',
    () async {
      final (:anna, ben: _, id: _) = await shared();
      final phone = await anna.pair('Anna phone', parent: TestDevice.caseless);
      anna.write('trip/notes.txt', 'private');
      await anna.sync();
      final report = await phone.sync();
      expect(
        [for (final issue in report.issues) (issue.kind, issue.path)],
        [(IssueKind.caseCollision, 'trip/notes.txt')],
      );
      expect(phone.read('Trip/notes.txt'), isNull);
    },
    skip: TestDevice.caseless == null ? 'Needs a folder that ignores case' : null,
    testOn: 'linux',
  );

  test('a file in place of the folder above does not stop the sync', () async {
    final (anna: _, :ben, id: _) = await shared();
    Directory(ben.file('Holidays').path).createSync();
    ben.rename('Trip', 'Holidays/Rome');
    await ben.sync();
    final phone = await ben.pair('Ben phone');
    phone.write('Holidays', 'a file');
    await phone.sync();
    await phone.sync();
    expect(files(phone), containsPair('Rome/plan.txt', 'one'));
    expect(files(phone), containsPair('Holidays', 'a file'));
  });

  test('while the owner is locked, the others wait, and can leave', () async {
    final (:anna, :ben, :id) = await shared();
    server.setApproved(anna.vault.keys.vaultId, false);
    final engine = ben.vault.engine();
    final report = await engine.sync();
    expect(report.issues.single.kind, IssueKind.sharedFolderRefused);
    final watch = Stopwatch()..start();
    expect(await engine.waitForRemoteChange(2), isFalse);
    expect(watch.elapsed, greaterThan(const Duration(seconds: 1)));
    engine.close();
    await ben.vault.leaveFolder(id, force: true);
    expect((await ben.sync()).issues, isEmpty);
    expect(files(ben)['Trip/plan.txt'], 'one');
  });

  test('nonsense from someone who wants to get in does not lock out the owner', () async {
    final (:anna, ben: _, :id) = await shared();
    server.addBrokenMember(id, (await TestDevice.first(server, 'Eve')).vault.keys.vaultId);
    final broken = (await anna.vault.sharing.members(id)).members.singleWhere((m) => !m.active);
    expect(broken.code, isNull);
    await anna.vault.sharing.removeMember(id, broken.id);
    expect((await anna.vault.sharing.members(id)).members, hasLength(2));
  });

  test('shared folders cannot be nested, and need a folder', () async {
    final (:anna, ben: _, id: _) = await shared();
    Matcher fails(SharingProblem problem) =>
        throwsA(isA<SharingException>().having((e) => e.problem, 'problem', problem));
    await expectLater(anna.vault.sharing.share('Trip/pictures', me: 'Anna'), fails(SharingProblem.nested));
    for (final path in ['', '.', '..', 'private.txt', 'trip', '/etc', '.antasync-tmp']) {
      await expectLater(anna.vault.sharing.share(path, me: 'Anna'), fails(SharingProblem.noFolder), reason: path);
    }
    await expectLater(anna.vault.sharing.share('./Trip/', me: 'Anna'), fails(SharingProblem.nested));
  });

  test('comparing everything again, or moving to another folder, loses nothing', () async {
    final (:anna, :ben, id: _) = await shared();
    ben.vault.resetState();
    await ben.sync();
    expect(files(ben), {'Trip/plan.txt': 'one', 'Trip/pictures/a.txt': 'a'});
    final next = Directory('${ben.home.path}/elsewhere')..createSync();
    final moved = ben.vault.changeFolder(next.path, move: false);
    final engine = moved.engine();
    await engine.sync();
    engine.close();
    expect(File('${next.path}/Trip/plan.txt').readAsStringSync(), 'one');
    await anna.sync();
    expect(files(anna)['Trip/plan.txt'], 'one');
    moved.close();
  });

  test('a running sync notices what others do in the folder', () async {
    final (:anna, :ben, id: _) = await shared();
    final engine = anna.vault.engine();
    await engine.sync();
    final news = engine.waitForRemoteChange(20);
    ben.write('Trip/plan.txt', 'news');
    await ben.sync();
    expect(await news, isTrue);
    engine.close();
  });

  test('links are read, with and without the app in front', () {
    final secret = 'a' * 43;
    for (final (text, byEmail) in [
      ('https://example.org/folder/#$secret', false),
      (' antasync:https://example.org/sub/folder/#m.$secret\n', true),
    ]) {
      final link = FolderLink.tryParse(text)!;
      expect((link.secret, link.byEmail), (secret, byEmail));
    }
    for (final text in ['', 'https://example.org/join/#$secret', 'https://example.org/folder/#short']) {
      expect(FolderLink.tryParse(text), isNull, reason: text);
    }
  });
}
