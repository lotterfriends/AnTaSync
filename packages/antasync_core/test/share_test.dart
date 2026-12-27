import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync_core/antasync_core.dart';
import 'package:antasync_core/src/crypto.dart';
import 'package:test/test.dart';

import 'support.dart';

/// What somebody who only has the link gets, by path. Null if the link does not work.
Future<Map<String, String>?> download(Uri link) async {
  final share = await ShareKeys.derive(decodeBase64Url(link.fragment));
  final http = HttpClient();
  Future<Uint8List?> get(String path) async {
    final request = await http.getUrl(link.resolve('/v1/shared$path'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${share.token}');
    final response = await request.close();
    final body = BytesBuilder();
    await response.forEach(body.add);
    return response.statusCode == 200 ? body.takeBytes() : null;
  }

  try {
    final answer = await get('');
    if (answer == null) return null;
    final sealed = (jsonDecode(utf8.decode(answer)) as Map<String, dynamic>)['content'] as String;
    final content = jsonDecode(await share.openContent(sealed)) as Map<String, dynamic>;
    final files = <String, String>{};
    for (final file in (content['files'] as List<dynamic>).cast<Map<String, dynamic>>()) {
      final bytes = BytesBuilder();
      for (final [String id, String key] in (file['chunks'] as List<dynamic>).cast<List<dynamic>>()) {
        bytes.add(await openWithKey(id, key, (await get('/chunks/$id'))!));
      }
      files[file['path'] as String] = utf8.decode(bytes.takeBytes());
    }
    return files;
  } finally {
    http.close(force: true);
  }
}

void main() {
  late TestServer server;
  setUpAll(() async => server = await TestServer.start());
  tearDownAll(() async {
    await server.stop();
    server.dataDir.deleteSync(recursive: true);
  });

  Matcher notSynced(String path) => throwsA(isA<NotSyncedException>().having((e) => e.path, 'path', path));

  test('a link leads to a file as it was, until it is withdrawn', () async {
    final a = await TestDevice.first(server, 'PC');
    final b = await a.pair('Phone');
    a.write('d/letter.txt', 'first');
    a.write('d/secret.txt', 'secret');
    await expectLater(a.vault.createShare('d/letter.txt'), notSynced('d/letter.txt'));
    await a.sync();
    final link = await a.vault.createShare('d/letter.txt');
    expect('$link', startsWith('${server.url}/share/#'));
    a.write('d/letter.txt', 'second');
    await expectLater(a.vault.createShare('d/letter.txt'), notSynced('d/letter.txt'));
    await a.sync();
    a.delete('d/letter.txt');
    await a.sync();
    await a.vault.deleteOldVersions();
    expect(await download(link), {'letter.txt': 'first'});

    await b.sync();
    final [share] = await b.vault.shares();
    expect([share.path, share.isFolder, share.link, share.expiresAt], ['d/letter.txt', false, link, null]);
    await b.vault.removeShare(share.id);
    await b.vault.removeShare(share.id);
    expect(await download(link), isNull);
    expect(await a.vault.shares(), isEmpty);
    await expectLater(a.vault.createShare('d/letter.txt'), throwsA(isA<NotOnServerException>()));
  });

  test('a link to a folder has everything in it, and nothing else', () async {
    final a = await TestDevice.first(server, 'PC');
    a.write('photos/1', 'one');
    a.write('photos/deep/2', 'one');
    a.write('photos/empty', '');
    a.write('photos2/3', 'three');
    a.write('photos/gone', 'gone');
    await a.sync();
    a.delete('photos/gone');
    await expectLater(a.vault.createShare('photos'), notSynced('photos/gone'));
    await a.sync();
    final end = DateTime.now().add(const Duration(days: 1));
    final link = await a.vault.createShare('photos', expiresAt: end);
    expect(await download(link), {'1': 'one', 'deep/2': 'one', 'empty': ''});
    final [share] = await a.vault.shares();
    expect([share.path, share.isFolder], ['photos', true]);
    expect(share.expiresAt!.millisecondsSinceEpoch, end.millisecondsSinceEpoch);

    // Another device deletes a file, and this one has not heard of it yet.
    final b = await a.pair('Phone');
    await b.sync();
    b.delete('photos/1');
    await b.sync();
    await expectLater(a.vault.createShare('photos'), notSynced('photos/1'));
    await a.vault.createShare('photos2');
    await a.sync();
    expect((await download(await a.vault.createShare('photos')))!.keys, ['deep/2', 'empty']);

    a.write('photos/new', 'new');
    await expectLater(a.vault.createShare('photos'), notSynced('photos/new'));
    await expectLater(a.vault.createShare('nothing'), throwsA(isA<NotOnServerException>()));
  });

  test('a link expires', () async {
    final a = await TestDevice.first(server, 'PC');
    a.write('x', 'x');
    await a.sync();
    final link = await a.vault.createShare('x', expiresAt: DateTime.now().add(const Duration(seconds: 2)));
    expect(await download(link), {'x': 'x'});
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(await download(link), isNull);
    expect(await a.vault.shares(), isEmpty);
  });
}
