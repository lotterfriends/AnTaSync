import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:antasync_core/antasync_core.dart';
import 'package:antasync_core/src/api.dart';
import 'package:antasync_core/src/crypto.dart';
import 'package:antasync_core/src/files.dart' show LocalFolder, setMode;
import 'package:antasync_core/src/state.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

final _isRoot = !Platform.isWindows && (Process.runSync('id', ['-u']).stdout as String).trim() == '0';

void main() {
  late TestServer server;
  setUpAll(() async => server = await TestServer.start());
  tearDownAll(() async {
    await server.stop();
    server.dataDir.deleteSync(recursive: true);
  });

  Future<(TestDevice, TestDevice)> pair() async {
    final a = await TestDevice.first(server, 'PC');
    return (a, await a.pair('Phone'));
  }

  test('new, changed and deleted files travel both ways', () async {
    final (a, b) = await pair();
    a.write('letter.txt', 'one');
    a.write('Folder/deep/ü 😀.txt', 'two');
    a.write('empty', '');
    expect((await a.sync()).uploaded, 3);
    expect((await b.sync()).downloaded, 3);
    expect(b.contents, a.contents);
    expect(
      b.file('letter.txt').lastModifiedSync().millisecondsSinceEpoch,
      a.file('letter.txt').lastModifiedSync().millisecondsSinceEpoch,
    );

    b.write('letter.txt', 'changed ä');
    b.delete('Folder/deep/ü 😀.txt');
    await b.sync();
    await a.sync();
    expect(a.contents, {'letter.txt': 'changed ä', 'empty': ''});
    expect(Directory(p.join(a.vault.config.folder, 'Folder')).existsSync(), isFalse);

    final idle = await a.sync();
    expect([idle.uploaded, idle.downloaded, idle.deleted], [0, 0, 0]);
  });

  test('changes on both sides keep both versions', () async {
    final (a, b) = await pair();
    a.write('a.txt', 'old');
    await a.sync();
    await b.sync();
    a.write('a.txt', 'from the PC');
    b.write('a.txt', 'from the phone');
    await a.sync();
    final report = await b.sync();
    expect(report.conflicts, hasLength(1));
    expect(report.conflicts.single, startsWith('a (conflict Phone '));
    await a.sync();
    expect(a.contents, {'a.txt': 'from the PC', report.conflicts.single: 'from the phone'});
    expect(b.contents, a.contents);
  });

  test('the same content on both sides is no conflict', () async {
    final (a, b) = await pair();
    a.write('a.txt', 'same');
    b.write('a.txt', 'same');
    await a.sync();
    final report = await b.sync();
    expect([report.conflicts.length, report.uploaded, report.downloaded], [0, 0, 0]);
  });

  test('a change beats a deletion', () async {
    final (a, b) = await pair();
    a.write('x', 'old');
    a.write('y', 'old');
    a.write('z', 'stays');
    await a.sync();
    await b.sync();
    a.delete('x');
    b.write('x', 'new');
    a.write('y', 'new');
    b.delete('y');
    await a.sync();
    await b.sync();
    await a.sync();
    expect(a.contents, {'x': 'new', 'y': 'new', 'z': 'stays'});
    expect(b.contents, a.contents);
  });

  test('a touched file is not sent again, and does not hide a deletion', () async {
    final (a, b) = await pair();
    a.write('x', '1');
    a.write('y', '1');
    await a.sync();
    await b.sync();
    b.file('x').setLastModifiedSync(DateTime(2020));
    a.delete('x');
    await a.sync();
    final report = await b.sync();
    expect([report.uploaded, report.deleted], [0, 1]);
    expect(b.contents, {'y': '1'});
  });

  test('large files go in chunks, and only changed chunks are transferred', () async {
    final (a, b) = await pair();
    final data = Uint8List.fromList(List.generate(chunkSize * 3 + 17, (_) => Random().nextInt(256)));
    a.file('large.bin').writeAsBytesSync(data);
    await a.sync();
    await b.sync();
    expect(b.file('large.bin').readAsBytesSync(), data);

    int stored() =>
        Directory(p.join(server.dataDir.path, 'chunks', a.vault.keys.vaultId))
            .listSync(recursive: true)
            .whereType<File>()
            .length;
    final before = stored();
    data[chunkSize + 5] ^= 1;
    a.file('large.bin').writeAsBytesSync(data);
    await a.sync();
    expect(stored(), before + 1);
    await b.sync();
    expect(b.file('large.bin').readAsBytesSync(), data);
  });

  test('an interrupted download continues where it stopped, unless the part is damaged', () async {
    final a = await TestDevice.first(server, 'PC');
    final data = Uint8List.fromList(List.generate(chunkSize * 2 + 9, (_) => Random().nextInt(256)));
    a.file('f').writeAsBytesSync(data);
    await a.sync();
    final manifest = a.vault.knownFiles().single;
    final api = Api(a.vault.config.server, a.vault.config.token);
    addTearDown(api.close);
    final part = File(p.join(a.home.path, 'part'));
    for (final (damage, fetched) in [(false, 1), (true, 2)]) {
      final bytes = Uint8List.fromList(data.sublist(0, chunkSize * 2 + 3));
      if (damage) bytes[chunkSize] ^= 1;
      part.writeAsBytesSync(bytes);
      var count = 0;
      await fetchTo(part, manifest, api, a.vault.keys, onChunk: () => count++);
      expect(part.readAsBytesSync(), data);
      expect(count, fetched);
    }
  });

  test('partial downloads survive a restart', () async {
    final (a, b) = await pair();
    final data = Uint8List.fromList(List.generate(chunkSize + 9, (_) => Random().nextInt(256)));
    a.file('f').writeAsBytesSync(data);
    await a.sync();
    final fileId = await a.vault.keys.fileId('f');
    b.file('.antasync-tmp/$fileId-1')
      ..createSync(recursive: true)
      ..writeAsBytesSync(data.sublist(0, chunkSize));
    // The server can no longer deliver the first chunk, so it has to come from the partial file.
    final first = a.vault.knownFiles().single.chunks.first;
    Directory(server.dataDir.path)
        .listSync(recursive: true)
        .whereType<File>()
        .singleWhere((f) => p.basename(f.path) == first)
        .deleteSync();
    await b.sync();
    expect(b.file('f').readAsBytesSync(), data);
    expect(b.file('.antasync-tmp').parent.listSync().map((e) => p.basename(e.path)), ['f']);
  });

  test('a renamed folder is moved, not downloaded again', () async {
    final (a, b) = await pair();
    a.write('old/photo.jpg', 'content');
    a.write('z', 'z');
    await a.sync();
    await b.sync();
    Directory(p.join(a.vault.config.folder, 'old')).renameSync(p.join(a.vault.config.folder, 'new'));
    await a.sync();
    // Without its chunks the server could not deliver the file.
    Directory(p.join(server.dataDir.path, 'chunks', a.vault.keys.vaultId)).deleteSync(recursive: true);
    await b.sync();
    expect(b.contents, {'new/photo.jpg': 'content', 'z': 'z'});
  });

  test('a file can take the place of a folder and the other way round', () async {
    final (a, b) = await pair();
    a.write('x', 'file');
    a.write('y/inside', 'file');
    await a.sync();
    await b.sync();
    a.delete('x');
    a.write('x/inside', 'new 1');
    Directory(p.join(a.vault.config.folder, 'y')).deleteSync(recursive: true);
    a.write('y', 'new 2');
    await a.sync();
    await b.sync();
    expect(b.contents, {'x/inside': 'new 1', 'y': 'new 2'});
  });

  test('an emptied or missing folder does not delete anything elsewhere', () async {
    final (a, b) = await pair();
    for (var i = 0; i < 12; i++) {
      a.write('$i', '$i');
    }
    await a.sync();
    await b.sync();
    final folder = Directory(a.vault.config.folder);
    folder.renameSync('${folder.path}-gone');
    await expectLater(a.sync(), throwsA(isA<FolderMissingException>()));
    folder.createSync();
    await expectLater(a.sync(), throwsA(isA<MassDeletionException>()));
    await b.sync();
    expect(b.contents, hasLength(12));

    expect((await a.sync(allowMassDeletion: true)).deleted, 12);
    await b.sync();
    expect(b.contents, isEmpty);
  });

  test('links are neither followed nor written through', () async {
    final (a, b) = await pair();
    final outside = Directory(p.join(b.home.path, 'outside'))..createSync();
    Link(p.join(b.vault.config.folder, 'dir')).createSync(outside.path);
    a.write('dir/file', 'x');
    await a.sync();
    final report = await b.sync();
    expect(report.issues.single, (kind: IssueKind.link, path: 'dir', detail: ''));
    expect(outside.listSync(), isEmpty);
  });

  test('a link in place of a file or folder is reported, and deletes nothing elsewhere', () async {
    final (a, b) = await pair();
    a.write('dir/one', '1');
    a.write('dir/two', '2');
    a.write('file', '3');
    a.write('other', '4');
    await a.sync();
    await b.sync();
    final folder = Directory(p.join(a.vault.config.folder, 'dir'));
    final moved = folder.renameSync(p.join(a.home.path, 'moved'));
    Link(folder.path).createSync(moved.path);
    a.delete('file');
    Link(a.file('file').path).createSync(p.join(a.home.path, 'nowhere'));

    final report = await a.sync();
    expect(
      {for (final issue in report.issues) (issue.kind, issue.path)},
      {(IssueKind.link, 'dir'), (IssueKind.link, 'file')},
    );
    expect(report.issues, hasLength(2));
    await b.sync();
    expect(b.contents, {'dir/one': '1', 'dir/two': '2', 'file': '3', 'other': '4'});

    // Deleted elsewhere, there is nothing left to tell. What is behind the link stays.
    Directory(p.join(b.vault.config.folder, 'dir')).deleteSync(recursive: true);
    b.write('file', 'changed');
    await b.sync();
    expect((await a.sync()).issues.single.path, 'file');
    expect(moved.listSync(), hasLength(2));

    Link(a.file('file').path).deleteSync();
    a.write('file', '5');
    expect((await a.sync()).issues, isEmpty);
    await b.sync();
    expect(a.contents.values, unorderedEquals(['5', 'changed', '4']));
    expect(b.contents, a.contents);
  });

  group('where case makes no difference,', () {
    Future<(TestDevice, TestDevice)> pairCaseless() async {
      final (a, _) = await pair();
      return (a, await a.pair('Tablet', parent: TestDevice.caseless));
    }

    test('a new spelling of a name reaches the other devices', () async {
      final (a, b) = await pairCaseless();
      for (var i = 0; i < 12; i++) {
        b.write('Folder/$i', '$i');
      }
      b.write('photo.jpg', 'x');
      await b.sync();
      await a.sync();
      b.rename('photo.jpg', 'Photo.jpg');
      b.rename('Folder', 'folder');
      final report = await b.sync();
      expect(report.issues, isEmpty);
      await a.sync();
      expect(b.contents.keys, containsAll(['Photo.jpg', 'folder/0']));
      expect(b.contents, hasLength(13));
      expect(a.contents, b.contents);
    });

    test('a new spelling from another device is taken over, and not undone', () async {
      final (a, b) = await pairCaseless();
      a.write('Folder/Sub/one', '1');
      a.write('Folder/Sub/two', '2');
      a.write('Folder/Sub/empty', '');
      a.write('photo.jpg', 'x');
      await a.sync();
      await b.sync();
      a.rename('photo.jpg', 'Photo.jpg');
      a.rename('Folder/Sub', 'Folder/sub');
      a.rename('Folder', 'folder');
      await a.sync();
      expect((await b.sync()).issues, isEmpty);
      final idle = await b.sync();
      expect([idle.uploaded, idle.downloaded, idle.deleted], [0, 0, 0]);
      expect(b.contents, {'folder/sub/one': '1', 'folder/sub/two': '2', 'folder/sub/empty': '', 'Photo.jpg': 'x'});
      await a.sync();
      expect(a.contents, b.contents);
    });

    test('changes in a folder with a new spelling are neither lost nor taken for conflicts', () async {
      final (a, b) = await pairCaseless();
      for (final name in ['same', 'changed there', 'changed here', 'deleted', 'renamed', 'empty']) {
        a.write('Folder/$name', name == 'empty' ? '' : name);
      }
      await a.sync();
      await b.sync();
      a.write('Folder/changed there', 'new there');
      a.delete('Folder/deleted');
      a.rename('Folder/renamed', 'Folder/Renamed');
      a.rename('Folder', 'folder');
      await a.sync();
      b.write('Folder/changed here', 'new here');
      b.write('Folder/new', 'new');
      final report = await b.sync();
      expect(report.issues, isEmpty);
      expect(report.conflicts, isEmpty);
      await a.sync();
      expect(b.contents, {
        'folder/same': 'same',
        'folder/changed there': 'new there',
        'folder/changed here': 'new here',
        'folder/Renamed': 'renamed',
        'folder/empty': '',
        'folder/new': 'new',
      });
      expect(a.contents, b.contents);
    });

    test('an empty folder does not undo the spelling of another device', () async {
      final (a, b) = await pairCaseless();
      Directory(b.file('Camera').path).createSync();
      a.write('camera/x', 'x');
      await a.sync();
      await b.sync();
      await b.sync();
      await a.sync();
      expect(b.contents, {'camera/x': 'x'});
      expect(a.contents, b.contents);
    });

    test('a file keeps its old name while the new one has no place', () async {
      final (a, b) = await pairCaseless();
      if (TestDevice.caseless!.path == Directory.systemTemp.path) {
        return markTestSkipped('Needs a second file system that respects case.');
      }
      a.write('Folder/moved', '1');
      a.write('Folder/stays', '2');
      await a.sync();
      await b.sync();
      Directory(a.file('folder').path).createSync();
      a.rename('Folder/moved', 'folder/moved');
      await a.sync();
      expect((await b.sync()).issues.single, (kind: IssueKind.caseCollision, path: 'folder/moved', detail: ''));
      expect(b.contents, {'Folder/moved': '1', 'Folder/stays': '2'});
      await a.sync();
      expect(a.contents, {'folder/moved': '1', 'Folder/stays': '2'});

      a.rename('Folder/stays', 'folder/stays');
      await a.sync();
      expect((await b.sync()).issues, isEmpty);
      expect(b.contents, {'folder/moved': '1', 'folder/stays': '2'});
    });

    test('a link with another spelling in place of a file deletes nothing elsewhere', () async {
      final (a, b) = await pairCaseless();
      b.write('photo.jpg', 'x');
      b.write('z', 'z');
      await b.sync();
      await a.sync();
      b.delete('photo.jpg');
      try {
        Link(b.file('Photo.jpg').path).createSync(b.file('z').path);
      } on FileSystemException {
        return markTestSkipped('No links here.');
      }
      expect((await b.sync()).issues.single.kind, IssueKind.link);
      await a.sync();
      expect(a.contents, {'photo.jpg': 'x', 'z': 'z'});
    });

    test('a changed file with a new spelling is not lost', () async {
      final (a, b) = await pairCaseless();
      b.write('photo.jpg', 'x');
      b.write('z', 'z');
      await b.sync();
      await a.sync();
      b.delete('photo.jpg');
      b.write('Photo.jpg', 'edited');
      await b.sync();
      await a.sync();
      expect(a.contents, {'Photo.jpg': 'edited', 'z': 'z'});
    });
  }, skip: TestDevice.caseless == null ? 'Needs a file system that ignores case, see TestDevice.caseless.' : false);

  test('names that differ only in case are reported where they cannot exist side by side', () async {
    final (a, _) = await pair();
    a.write('Folder/one', '1');
    a.write('folder/two', '2');
    if (a.contents.length != 2 || !a.contents.containsKey('folder/two')) return;
    await a.sync();
    final b = await a.pair('Tablet', parent: TestDevice.caseless);
    final report = await b.sync();
    expect(report.issues.single.kind, IssueKind.caseCollision);
    await b.sync();
    expect(b.contents, hasLength(1));
    await a.sync();
    expect(a.contents, {'Folder/one': '1', 'folder/two': '2'});
  }, skip: TestDevice.caseless == null ? 'Needs a file system that ignores case, see TestDevice.caseless.' : false);

  test('older versions and deleted files can be restored', () async {
    final (a, b) = await pair();
    a.write('a', 'one');
    a.write('b', 'b');
    await a.sync();
    a.write('a', 'two!');
    await a.sync();
    a.delete('a');
    await a.sync();
    final versions = (await a.vault.history('a')).versions;
    expect(versions.map((v) => (v.rev, v.manifest.deleted)), [(3, true), (2, false), (1, false)]);
    await a.vault.restore(versions.last);
    expect(a.contents, {'a': 'one', 'b': 'b'});
    await a.sync();
    await b.sync();
    expect(b.contents, {'a': 'one', 'b': 'b'});
  });

  test('damaged versions do not hide the good ones, however many there are', () async {
    final (a, _) = await pair();
    a.write('a', 'good');
    await a.sync();
    final api = Api(a.vault.config.server, a.vault.config.token);
    addTearDown(api.close);
    final fileId = await a.vault.keys.fileId('a');
    for (var rev = 1; rev <= 205; rev++) {
      await api.commit(fileId, baseRev: rev, meta: 'eA', chunks: const []);
    }
    final version = (await a.vault.history('a')).versions.single;
    a.delete('a');
    await a.vault.restore(version);
    expect(a.contents, {'a': 'good'});
  });

  test('forgetting the state loses nothing', () async {
    final (a, b) = await pair();
    a.write('a', '1');
    a.write('b', '1');
    await a.sync();
    await b.sync();
    b.vault.resetState();
    b.delete('a');
    b.write('c', 'new');
    await b.sync();
    await a.sync();
    expect(a.contents, {'a': '1', 'b': '1', 'c': 'new'});
    expect(b.contents, a.contents);
  });

  test('the server sees neither names nor content', () async {
    final a = await TestDevice.first(server, 'SecretDevice');
    a.write('SecretFolder/SecretName.txt', 'SecretContent');
    await a.sync();
    for (final file in server.dataDir.listSync(recursive: true).whereType<File>()) {
      final raw = String.fromCharCodes(file.readAsBytesSync());
      expect(raw.contains('Secret'), isFalse, reason: file.path);
      expect(raw.contains(encodeBase64Url(a.vault.keys.masterKey)), isFalse, reason: file.path);
      expect(raw.contains(a.vault.config.token), isFalse, reason: file.path);
    }
  });

  test('forged or replayed versions are not accepted', () async {
    final (a, b) = await pair();
    a.write('a', '1');
    await a.sync();
    await b.sync();
    final api = Api(a.vault.config.server, a.vault.config.token);
    addTearDown(api.close);
    final fileId = await a.vault.keys.fileId('a');
    final old = (await api.history(fileId)).versions.single;
    await api.commit(fileId, baseRev: 1, meta: old.meta, chunks: const []);
    b.write('a', 'edited meanwhile');
    b.write('b', '2');
    final report = await b.sync();
    expect([for (final i in report.issues) (i.kind, i.path)], [(IssueKind.damaged, 'a')]);
    expect(report.uploaded, 1, reason: 'the other files go on');
    expect(b.contents, {'a': 'edited meanwhile', 'b': '2'});
  });

  test('metadata of a newer version are skipped, reported, and read after an update', () async {
    final (a, b) = await pair();
    final keys = a.vault.keys;
    final api = Api(a.vault.config.server, a.vault.config.token);
    addTearDown(api.close);
    final fileId = await keys.fileId('new');
    await api.commit(fileId, baseRev: 0, meta: await keys.sealMeta(fileId, 1, '{"path":"new"}'), chunks: const []);
    a.write('a', '1');
    expect((await a.sync()).uploaded, 1);
    final report = await b.sync();
    expect(report.issues.single.path, startsWith('Unknown file'));
    expect(b.contents, {'a': '1'});
    b.write('new', 'x');
    expect((await b.sync()).issues.single.path, 'new');
    b.delete('new');

    const known = Manifest(path: 'new', size: 0, modifiedMs: 0, chunks: [], device: 'x');
    await api.commit(fileId, baseRev: 1, meta: await keys.sealMeta(fileId, 2, known.toJson()), chunks: const []);
    expect((await b.sync()).issues, isEmpty);
    expect(b.contents, {'a': '1', 'new': ''});
  });

  test('a file can be exempt from versioning, for all devices', () async {
    final (a, b) = await pair();
    Future<List<int>> revs() async => [for (final v in (await b.vault.history('log')).versions) v.rev];
    a.write('log', '1');
    await expectLater(a.vault.setVersioned('log', false), throwsA(isA<NotOnServerException>()));
    await a.sync();
    a.write('log', '2');
    await a.sync();
    await b.sync();
    await a.vault.setVersioned('log', false);
    expect((await b.vault.history('log')).versioned, isFalse);
    expect(await revs(), [2]);
    b.write('log', 'three');
    expect((await b.sync()).conflicts, isEmpty);
    expect((await a.sync()).downloaded, 1);
    expect(a.contents, {'log': 'three'});
    expect(await revs(), [3]);

    a.delete('log');
    await a.sync();
    await a.vault.restore((await a.vault.history('log')).versions.last);
    expect(a.contents, {'log': 'three'});
  });

  test('a file that changes faster than it can be downloaded is reported', () async {
    final (a, b) = await pair();
    a.write('log', '0');
    await a.sync();
    await a.vault.setVersioned('log', false);

    // Between this device and the server: before each chunk is served, the other device replaces it.
    var changes = 0;
    final client = HttpClient();
    final proxy = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async {
      client.close(force: true);
      await proxy.close(force: true);
    });
    proxy.listen((request) async {
      if (request.method == 'GET' && request.uri.path.startsWith('/v1/chunks/')) {
        a.write('log', 'change ${++changes}');
        await a.sync();
      }
      final forward = await client.openUrl(request.method, server.url.resolve('${request.uri}'));
      forward.headers.set('authorization', request.headers.value('authorization')!);
      await forward.addStream(request);
      final answer = await forward.close();
      request.response.statusCode = answer.statusCode;
      await answer.pipe(request.response);
    });
    final direct = b.vault.config;
    b.store.save(DeviceConfig.fromJson({...direct.toJson(), 'server': 'http://127.0.0.1:${proxy.port}'}));
    final slow = (await Vault.open(b.store))!;
    final engine = slow.engine();
    final report = await engine.sync();
    engine.close();
    slow.close();
    expect(changes, greaterThan(1));
    expect([for (final i in report.issues) (i.kind, i.path)], [(IssueKind.changing, 'log')]);

    expect((await b.sync()).issues, isEmpty);
    expect(b.contents, a.contents);
  });

  test('fields of a newer version survive a change of the file', () async {
    final (a, b) = await pair();
    final keys = a.vault.keys;
    final api = Api(a.vault.config.server, a.vault.config.token);
    addTearDown(api.close);
    final fileId = await keys.fileId('a');
    const json = '{"path":"a","size":0,"modified":0,"chunks":[],"mode":493}';
    await api.commit(fileId, baseRev: 0, meta: await keys.sealMeta(fileId, 1, json), chunks: const []);
    await b.sync();
    b.write('a', 'changed');
    await b.sync();
    expect((await a.vault.history('a')).versions.first.manifest.extra, {'mode': 493});
  });

  test('a path out of the folder is refused even from a paired device', () async {
    final (a, b) = await pair();
    final api = Api(a.vault.config.server, a.vault.config.token);
    addTearDown(api.close);
    final keys = a.vault.keys;
    const evil = Manifest(path: '../evil', size: 0, modifiedMs: 0, chunks: [], device: 'x');
    final fileId = await keys.fileId(evil.path);
    await api.commit(fileId, baseRev: 0, meta: await keys.sealMeta(fileId, 1, evil.toJson()), chunks: const []);
    expect((await b.sync()).issues.single.kind, IssueKind.badName);
    expect(File(p.join(b.home.path, 'evil')).existsSync(), isFalse);
  });

  test('a path out of the folder is refused also if it looks like a renamed file', () async {
    final (a, b) = await pair();
    a.write('a', 'payload');
    await a.sync();
    await b.sync();
    final api = Api(a.vault.config.server, a.vault.config.token);
    addTearDown(api.close);
    final chunks = a.vault.knownFiles().single.chunks;
    for (final (rev, m) in [
      (2, const Manifest.deletion(path: 'a', modifiedMs: 0, device: 'x')),
      (1, Manifest(path: '../sub/evil', size: 7, modifiedMs: 0, chunks: chunks, device: 'x')),
    ]) {
      final fileId = await a.vault.keys.fileId(m.path);
      final meta = await a.vault.keys.sealMeta(fileId, rev, m.toJson());
      await api.commit(fileId, baseRev: rev - 1, meta: meta, chunks: m.chunks);
    }
    expect((await b.sync()).issues.single.kind, IssueKind.badName);
    expect(Directory(p.join(b.home.path, 'sub')).existsSync(), isFalse);
  });

  test('a file that cannot be looked at is not taken for deleted', () async {
    final (a, b) = await pair();
    a.write('docs/x', '1');
    a.write('y', '1');
    await a.sync();
    await b.sync();
    final docs = p.join(a.vault.config.folder, 'docs');
    setMode(docs, 0x124); // r--r--r--: the names can be read, but nothing else.
    addTearDown(() => setMode(docs, 0x1ed));
    final report = await a.sync();
    expect((report.deleted, report.issues.single.path), (0, 'docs/x'));
    await b.sync();
    expect(b.read('docs/x'), '1');
  }, skip: Platform.isWindows || _isRoot ? 'needs file permissions that keep the user out' : false);

  test('a new version keeps the permissions of the file', () async {
    final (a, b) = await pair();
    const modes = {'secret': 0x180, 'run.sh': 0x1ed};
    for (final MapEntry(key: name, value: mode) in modes.entries) {
      a.write(name, '1');
      setMode(a.file(name).path, mode);
    }
    await a.sync();
    await b.sync();
    for (final name in modes.keys) {
      b.write(name, 'changed');
    }
    await b.sync();
    await a.sync();
    expect(a.contents, {'secret': 'changed', 'run.sh': 'changed'});
    expect({for (final name in modes.keys) name: a.file(name).statSync().mode & 0x1ff}, modes);
    await a.vault.restore((await a.vault.history('secret')).versions.last);
    expect(a.file('secret').statSync().mode & 0x1ff, modes['secret']);
  }, testOn: '!windows');

  test('a folder with the settings in it is refused, also through a link', () async {
    final home = Directory.systemTemp.createTempSync('antasync-home-');
    addTearDown(() => home.deleteSync(recursive: true));
    final store = ConfigStore(p.join(home.path, '.config', 'antasync'));
    final link = Link('${home.path}-link')..createSync(home.path);
    addTearDown(link.deleteSync);
    final refused = throwsA(
      isA<FileOperationException>().having((e) => e.reason, 'reason', FileOperationError.containsSettings),
    );
    for (final folder in [home.path, link.path, p.join(store.directory, 'files')]) {
      final setUp = Vault.create(store, server: server.url, setupToken: setupToken, deviceName: 'PC', folder: folder);
      await expectLater(setUp, refused);
    }
    final (a, _) = await pair();
    expect(() => a.vault.changeFolder(p.join(a.home.path, 'config', 'files'), move: false), refused);
  });

  test('a removed device cannot come back with a pairing code it made before', () async {
    final (a, b) = await pair();
    final code = (await b.vault.createPairingCode()).code;
    await a.vault.removeDevice(b.vault.config.deviceId);
    final store = ConfigStore(p.join(b.home.path, 'again'));
    final back = Vault.join(store, code: code, deviceName: 'Back', folder: p.join(b.home.path, 'again-files'));
    await expectLater(back, throwsA(isA<ApiException>().having((e) => e.code, 'code', 'invalid-invite')));
  });

  test('a removed device is locked out', () async {
    final (a, b) = await pair();
    final other = (await a.vault.devices()).singleWhere((d) => !d.isThis);
    expect(other.name, 'Phone');
    await a.vault.removeDevice(other.id);
    await expectLater(b.sync(), throwsA(isA<AuthException>()));
  });

  test('a server restored from a backup is noticed, and a new comparison repairs it', () async {
    final own = await TestServer.start();
    final a = await TestDevice.first(own, 'PC');
    a.write('a', '1');
    await a.sync();
    await own.stop();
    final backup = Directory('${own.dataDir.path}-backup');
    addTearDown(() {
      own.dataDir.deleteSync(recursive: true);
      backup.deleteSync(recursive: true);
    });
    Process.runSync('cp', ['-a', own.dataDir.path, backup.path]);
    await own.restart();
    a.write('b', '2');
    await a.sync();
    await own.stop();
    own.dataDir.deleteSync(recursive: true);
    Process.runSync('cp', ['-a', backup.path, own.dataDir.path]);
    await own.restart();
    addTearDown(own.stop);

    await expectLater(a.sync(), throwsA(isA<ServerRollbackException>()));
    a.vault.resetState();
    expect((await a.sync()).uploaded, 1);
    expect(a.contents, {'a': '1', 'b': '2'});
  });

  test('a restored backup is noticed even if another device has caught up', () async {
    final own = await TestServer.start();
    final a = await TestDevice.first(own, 'PC');
    final b = await a.pair('Phone');
    final backup = Directory('${own.dataDir.path}-backup');
    addTearDown(() {
      own.dataDir.deleteSync(recursive: true);
      backup.deleteSync(recursive: true);
    });
    a.write('a', '1');
    await a.sync();
    await b.sync();
    await own.stop();
    Process.runSync('cp', ['-a', own.dataDir.path, backup.path]);
    await own.restart();
    a.write('a', 'from the PC');
    await a.sync();
    await own.stop();
    own.dataDir.deleteSync(recursive: true);
    Process.runSync('cp', ['-a', backup.path, own.dataDir.path]);
    await own.restart();
    addTearDown(own.stop);
    b.write('a', 'from the phone');
    b.write('b', '2');
    await b.sync();

    await expectLater(a.sync(), throwsA(isA<ServerRollbackException>()));
    a.vault.resetState();
    await a.sync();
    await b.sync();
    expect(a.contents, b.contents);
    expect(a.contents.values, unorderedEquals(['from the PC', 'from the phone', '2']));
  });

  test('two syncs of the same folder do not run at once', () async {
    final a = await TestDevice.first(server, 'PC');
    for (var i = 0; i < 20; i++) {
      a.write('$i', '$i');
    }
    final first = a.sync();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await expectLater(a.sync(), throwsA(isA<SyncBusyException>()));
    await first;
  });

  test('joining works with the recovery key and an invite from the server', () async {
    final a = await TestDevice.first(server, 'PC');
    a.write('a', '1');
    await a.sync();
    final result = Process.runSync(
      Platform.environment['NODE'] ?? 'node',
      ['../../server/src/main.ts', 'invite', a.vault.keys.vaultId],
      environment: {'ANTASYNC_DATA': server.dataDir.path},
    );
    final code = PairingCode(
      server: server.url,
      masterKey: await decodeRecoveryKey(await a.vault.keys.recoveryKey()),
      invite: (result.stdout as String).trim().split('\n').last,
    );
    final home = Directory(p.join(a.home.path, 'new'))..createSync();
    final store = ConfigStore(p.join(home.path, 'config'));
    final vault = await Vault.join(store, code: code, deviceName: 'New', folder: p.join(home.path, 'files'));
    addTearDown(vault.close);
    final engine = vault.engine();
    await engine.sync();
    engine.close();
    expect(File(p.join(home.path, 'files', 'a')).readAsStringSync(), '1');
    if (!Platform.isWindows) {
      expect(FileStat.statSync(p.join(store.directory, 'config.json')).modeString(), 'rw-------');
    }
  });

  test('random changes on three devices always end in the same state', () async {
    final random = Random(42);
    final a = await TestDevice.first(server, 'A');
    final devices = [a, await a.pair('B'), await a.pair('C')];
    const names = ['a', 'b', 'c', 'd/a', 'd/b', 'd/e/a'];
    for (var round = 0; round < 25; round++) {
      for (final device in devices) {
        for (var i = 0; i < random.nextInt(4); i++) {
          final name = names[random.nextInt(names.length)];
          if (random.nextInt(3) == 0 && device.file(name).existsSync()) {
            device.delete(name);
          } else {
            device.write(name, '${random.nextInt(1000)}');
          }
        }
        if (random.nextBool()) await device.sync(allowMassDeletion: true);
      }
      // Now and then two of them at the same time.
      await Future.wait([for (final d in devices.take(2)) d.sync(allowMassDeletion: true)]);
    }
    for (var i = 0; i < 2; i++) {
      for (final device in devices) {
        await device.sync(allowMassDeletion: true);
      }
    }
    expect(devices[1].contents, devices[0].contents);
    expect(devices[2].contents, devices[0].contents);
    expect(devices[0].contents.keys.where((k) => k.startsWith('.')), isEmpty);
  });

  test('a full vault holds up only what does not fit, and deleting makes room', () async {
    final (a, b) = await pair();
    server.setQuota(a.vault.keys.vaultId, 50000);
    a.write('first', 'x' * 30000);
    expect((await a.sync()).issues, isEmpty);
    a.write('big', 'y' * 30000);
    a.write('small', 'z');
    b.write('other', 'from B');
    await b.sync();
    final report = await a.sync();
    expect(report.issues.map((i) => (i.kind, i.path)), [(IssueKind.quota, 'big')]);
    expect(a.read('other'), 'from B');
    final full = await a.vault.usage();
    expect(full.limit, 50000);
    expect(full.used, lessThan(35000), reason: 'nothing of the big file was uploaded');

    a.delete('first');
    expect((await a.sync()).issues.single.kind, IssueKind.quota);
    expect((await a.vault.usage()).old, greaterThan(30000));
    await a.vault.deleteOldVersions();
    expect((await a.vault.usage()).old, 0);
    expect((await a.sync()).issues, isEmpty);
    await b.sync();
    expect(b.contents, a.contents);
    expect(b.contents.keys, unorderedEquals(['big', 'small', 'other']));
  });

  test('renaming in a full vault does not lose the file on other devices', () async {
    final (a, b) = await pair();
    a.write('old/a', 'x' * 30000);
    await a.sync();
    await b.sync();
    server.setQuota(a.vault.keys.vaultId, 1000);
    a.rename('old', 'new');
    expect((await a.sync()).issues, isEmpty);
    await b.sync();
    expect(b.contents, {'new/a': 'x' * 30000});
  });

  test('a file and its copy need the room only once', () async {
    final a = await TestDevice.first(server, 'A');
    server.setQuota(a.vault.keys.vaultId, 50000);
    for (final name in ['a', 'b', 'c']) {
      a.write(name, 'x' * 30000);
    }
    expect((await a.sync()).issues, isEmpty);
  });

  test('a file that does not fit is not read again until it changes', () async {
    final a = await TestDevice.first(server, 'A');
    server.setQuota(a.vault.keys.vaultId, 10000);
    a.write('big', 'x' * 30000);
    expect((await a.sync()).issues.single.kind, IssueKind.quota);
    final info = LocalFolder(a.vault.config.folder).stat('big')!;
    String? known() {
      final state = SyncState(a.store.statePath);
      try {
        return state.refused('big', size: info.size, modifiedUs: info.modifiedUs, changedUs: info.changedUs);
      } finally {
        state.close();
      }
    }

    expect(known(), isNotNull);
    expect((await a.sync()).issues.single.kind, IssueKind.quota);
    a.write('big', 'small now');
    expect((await a.sync()).uploaded, 1);
    expect(known(), isNull);
  });

  test('large files uploaded together do not leave parts of themselves in a full vault', () async {
    final a = await TestDevice.first(server, 'A');
    server.setQuota(a.vault.keys.vaultId, 14 * 1000 * 1000);
    for (var i = 0; i < 4; i++) {
      final random = Random(i);
      final words = Uint32List.fromList([for (var n = 0; n < 9 * 250 * 1000; n++) random.nextInt(1 << 32)]);
      a.file('f$i').writeAsBytesSync(words.buffer.asUint8List());
    }
    final report = await a.sync();
    expect(report.uploaded, 1);
    expect(report.issues, hasLength(3));
  });

  test('a server with an administration lets a vault in only after approval', () async {
    const password = 'password-for-the-tests';
    final managed = await TestServer.start(adminPassword: password);
    addTearDown(managed.stop);
    final a = await TestDevice.first(managed, 'A');
    a.write('note', 'text');
    final error = await a.sync().then<Object?>((_) => null, onError: (Object e) => e);
    final status = statusForError(error!, null)!;
    expect(status.problem, SyncProblem.notApproved);
    expect(a.vault.keys.vaultId, startsWith(status.detail));
    expect(status.detail, hasLength(8));

    final other = await TestDevice.first(managed, 'B');
    await other.vault.leave();
    expect(other.store.load(), isNull, reason: 'signing out does not need the approval');

    final http = HttpClient();
    addTearDown(() => http.close(force: true));
    final signIn = await http.postUrl(managed.url.resolve('/v1/admin/session'));
    signIn.headers.set('authorization', 'Bearer $password');
    signIn.write('{}');
    final signedIn = await signIn.close();
    await signedIn.drain<void>();
    final approve = await http.patchUrl(managed.url.resolve('/v1/admin/vaults/${a.vault.keys.vaultId}'));
    approve.cookies.addAll(signedIn.cookies);
    approve.write('{"approved": true}');
    expect((await approve.close()).statusCode, 204);
    expect((await a.sync()).issues, isEmpty);
  });

  test('deleting the data on the server keeps the files and signs out every device', () async {
    final a = await TestDevice.first(server, 'A');
    final b = await a.pair('B');
    a.write('a', '1');
    await a.sync();
    await b.sync();
    await a.vault.deleteFromServer();
    expect(a.store.load(), isNull);
    await expectLater(b.sync(), throwsA(isA<AuthException>()));
    expect(a.contents, {'a': '1'});
    expect(b.contents, {'a': '1'});
    expect(Directory(p.join(server.dataDir.path, 'chunks', a.vault.keys.vaultId)).existsSync(), isFalse);
  });
}
