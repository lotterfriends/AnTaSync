import 'dart:convert';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:antasync_core/src/files.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late TestServer server;
  setUpAll(() async => server = await TestServer.start());
  tearDownAll(() async {
    await server.stop();
    server.dataDir.deleteSync(recursive: true);
  });

  List<(String, EntryState)> states(TestDevice device, [String dir = '']) => [
    for (final e in device.vault.files.list(dir)) (e.path, e.state),
  ];

  Matcher refuses(FileOperationError reason) =>
      throwsA(isA<FileOperationException>().having((e) => e.reason, 'reason', reason));

  test('the list shows what is synced, pending and still to come', () async {
    final a = await TestDevice.first(server, 'PC');
    final b = await a.pair('Phone');
    a.write('sub/deep/x', '1');
    a.write('B', '1');
    a.write('a', '1');
    a.write('sub0', '1');
    await a.sync();
    a.write('B', 'changed');
    a.write('.antasync-tmp/part', 'x');
    expect(states(a), [
      ('sub', EntryState.synced),
      ('a', EntryState.synced),
      ('B', EntryState.pending),
      ('sub0', EntryState.synced),
    ]);
    expect(states(a, 'sub/deep'), [('sub/deep/x', EntryState.synced)]);

    await b.sync();
    b.delete('a');
    b.vault.resetState();
    expect(states(b).where((e) => e.$1 == 'a'), isEmpty, reason: 'nothing known about the server');
    await b.sync();
    expect(states(b).toSet(), states(b).map((e) => (e.$1, EntryState.synced)).toSet());
  });

  test('a changed text is written, and never over the change of someone else', () async {
    final a = await TestDevice.first(server, 'PC');
    final b = await a.pair('Phone');
    a.write('sub/note.md', 'one');
    await a.sync();
    await b.sync();
    final files = a.vault.files;
    final before = files.stat('sub/note.md')!;
    String write(String text) =>
        files.write('sub/note.md', utf8.encode(text), expected: before, device: a.vault.config.deviceName);
    expect(write('two'), 'sub/note.md');
    expect(states(a, 'sub'), [('sub/note.md', EntryState.pending)]);
    await a.sync();
    await b.sync();
    expect(b.read('sub/note.md'), 'two');

    // The file is not as it was when it was opened.
    if (!Platform.isWindows) Process.runSync('chmod', ['600', files.absolute('sub/note.md')]);
    final copy = write('three');
    if (!Platform.isWindows) expect(File(files.absolute(copy)).statSync().mode & 0x1ff, 6 << 6);
    expect(copy, matches(RegExp(r'^sub/note \(conflict PC .*\)\.md$')));
    expect(a.read('sub/note.md'), 'two');
    expect(a.read(copy), 'three');

    Directory(files.absolute('sub')).deleteSync(recursive: true);
    expect(write('four'), 'sub/note.md', reason: 'a change beats a deletion');
    expect(a.read('sub/note.md'), 'four');
    expect(
      Directory(files.absolute('')).listSync().map((e) => p.basename(e.path)),
      isNot(contains(contains('-write-'))),
    );
  });

  test('the name of a copy is not too long for the file system', () {
    final path = 'sub/${'\u{1F600}' * 60}.md';
    final name = p.posix.basename(LocalFolder('/none').conflictPath(path, 'PC'));
    expect(utf8.encode(name).length, inInclusiveRange(250, 255));
    expect(name, matches(RegExp('^(\u{1F600})+ \\(conflict PC .*\\)\\.md\$', unicode: true)));
  });

  test('files that have not arrived yet are listed, deleted ones are not', () async {
    final a = await TestDevice.first(server, 'PC');
    a.write('sub/x', '1');
    a.write('empty', '');
    a.write('empty too', '');
    await a.sync();
    final b = await a.pair('Phone');
    // The server knows about sub/x, but can no longer deliver it.
    Directory(p.join(server.dataDir.path, 'chunks', a.vault.keys.vaultId)).deleteSync(recursive: true);
    final report = await b.sync();
    expect(report.issues.map((i) => (i.kind, i.path)), [(IssueKind.damaged, 'sub/x')]);
    b.delete('empty');
    expect(states(b), [('sub', EntryState.remoteOnly), ('empty too', EntryState.synced)]);
    expect(states(b, 'sub').isEmpty, isFalse);
  });

  test('the search finds files and folders everywhere', () async {
    final a = await TestDevice.first(server, 'PC');
    a.write('Holiday/2026/Beach photo.jpg', '1');
    a.write('Holiday/list.txt', '1');
    a.write('photos/x', '1');
    a.write('Gru\u0308\u00dfe.txt', '1');
    a.write('.antasync-tmp/photo', '1');
    await a.sync();
    a.write('new/PHOTO', '1');
    Future<List<String>> search(TestDevice device, String query) async => [
      for (final e in await device.vault.files.search(query)) e.path,
    ];
    expect(await search(a, 'photo'), ['photos', 'Holiday/2026/Beach photo.jpg', 'new/PHOTO']);
    expect(await search(a, ' photo  holiday'), ['Holiday/2026/Beach photo.jpg']);
    expect(await search(a, 'holiday/list'), ['Holiday/list.txt']);
    expect(await search(a, 'holiday'), ['Holiday'], reason: 'not everything in it');
    expect(await search(a, 'GR\u00dc\u00dfE'), ['Gru\u0308\u00dfe.txt']);
    expect(await search(a, 'photo train'), isEmpty);
    expect(await search(a, ' / '), isEmpty);

    // What has not arrived yet is found as well.
    final b = await a.pair('Phone');
    Directory(p.join(server.dataDir.path, 'chunks', a.vault.keys.vaultId)).deleteSync(recursive: true);
    await b.sync();
    final found = await b.vault.files.search('beach');
    expect(found.map((e) => (e.path, e.state)), [('Holiday/2026/Beach photo.jpg', EntryState.remoteOnly)]);
    expect(await search(b, '2026'), ['Holiday/2026']);
    b.write('Holiday/other', '1');
    expect(await search(b, 'holiday'), ['Holiday'], reason: 'once, although it is here and on the server');
  });

  test('what is behind a link is not listed, found or taken for a synced folder', () async {
    final a = await TestDevice.first(server, 'PC');
    a.write('Photos/deep/beach.jpg', '1');
    await a.sync();
    final b = await a.pair('Laptop');
    final outside = Directory(p.join(b.home.path, 'drive', 'deep'))..createSync(recursive: true);
    File(p.join(outside.path, 'secret.txt')).writeAsStringSync('1');
    Directory(b.vault.config.folder).createSync(recursive: true);
    Link(p.join(b.vault.config.folder, 'Photos')).createSync(outside.parent.path);
    await b.sync();
    expect(await b.vault.files.search('secret'), isEmpty);
    expect(states(b, 'Photos/deep'), [('Photos/deep/beach.jpg', EntryState.remoteOnly)]);
    expect((await b.vault.files.search('beach')).single.state, EntryState.remoteOnly);
  }, skip: Platform.isWindows ? 'links need special rights' : false);

  test('searches at the same time do not lock each other out', () async {
    final a = await TestDevice.first(server, 'PC');
    a.write('photo', '1');
    await a.sync();
    final found = await Future.wait([for (var i = 0; i < 40; i++) a.vault.files.search('photo')]);
    expect(found.map((entries) => entries.length).toSet(), {1});
  });

  test('file operations reach the other devices', () async {
    final a = await TestDevice.first(server, 'PC');
    final b = await a.pair('Phone');
    final files = a.vault.files;
    final outside = File(p.join(a.home.path, 'photo.jpg'))..writeAsStringSync('1');
    files.createFolder('', 'album');
    expect(await files.import(outside.path, 'album'), 'album/photo.jpg');
    outside.writeAsStringSync('2');
    expect(await files.import(outside.path, 'album'), 'album/photo (2).jpg');
    await a.sync();
    files.move('album/photo.jpg', '', 'first.jpg');
    files.move('album', '', 'holiday');
    await a.sync();
    await b.sync();
    expect(b.contents, {'first.jpg': '1', 'holiday/photo (2).jpg': '2'});
    files.delete('holiday');
    await a.sync();
    await b.sync();
    expect(b.contents, {'first.jpg': '1'});
  });

  test('refuses names and moves that would lose or hide files', () async {
    final a = await TestDevice.first(server, 'PC');
    final files = a.vault.files;
    a.write('a', '1');
    a.write('d/b', '1');
    expect(() => files.move('a', 'd', 'b'), refuses(FileOperationError.exists));
    expect(() => files.move('d', 'd', 'x'), refuses(FileOperationError.intoItself));
    for (final name in ['..', '', 'x/y', '.antasync-x']) {
      expect(() => files.move('a', '', name), refuses(FileOperationError.invalidName), reason: name);
    }
    expect(a.contents, {'a': '1', 'd/b': '1'});
  });

  Future<Map<String, String>> syncAt(Vault vault) async {
    final engine = vault.engine();
    final report = await engine.sync();
    engine.close();
    expect([report.uploaded, report.deleted, report.conflicts.length], [0, 0, 0]);
    final root = vault.config.folder;
    return {
      for (final f in Directory(root).listSync(recursive: true).whereType<File>())
        p.split(p.relative(f.path, from: root)).join('/'): f.readAsStringSync(),
    };
  }

  test('changing the folder moves the files or fetches them again', () async {
    final a = await TestDevice.first(server, 'PC');
    a.write('d/x', '1');
    a.write('y', '1');
    await a.sync();
    final old = a.vault.config.folder;
    expect(() => a.vault.changeFolder(p.join(old, 'd'), move: false), refuses(FileOperationError.intoItself));
    expect(() => a.vault.changeFolder(a.home.path, move: true), refuses(FileOperationError.intoItself));

    final moved = a.vault.changeFolder(p.join(a.home.path, 'new', 'place'), move: true);
    addTearDown(moved.close);
    expect(Directory(old).existsSync(), isFalse);
    expect(await syncAt(moved), {'d/x': '1', 'y': '1'});

    final fresh = moved.changeFolder(p.join(a.home.path, 'other'), move: false);
    addTearDown(fresh.close);
    expect(await syncAt(fresh), {'d/x': '1', 'y': '1'});
    expect(File(p.join(moved.config.folder, 'y')).existsSync(), isTrue);
    expect(a.store.load()!.folder, fresh.config.folder);
    expect(() => fresh.changeFolder(moved.config.folder, move: true), refuses(FileOperationError.exists));
  });

  test('links do not lead into shared folders, or to what contains one', () {
    final files = FileManager('/synced', '/state', [(path: 'Trips/Rome', statePath: '/other')]);
    expect(['Trips', 'Trips/Rome', 'Trips/Rome/a.txt'].where(files.canLink), isEmpty);
    expect(['Trips/Rome2', 'Trips/a.txt', 'Rome'].every(files.canLink), isTrue);
  });
}
