import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync_core/antasync_core.dart';
import 'package:antasync_core/src/crypto.dart';
import 'package:antasync_core/src/folder_keys.dart';
import 'package:test/test.dart';

void main() {
  test('matches the published test vectors', () async {
    final v = jsonDecode(File('../../docs/test-vectors.json').readAsStringSync()) as Map<String, dynamic>;
    final chunk = v['chunk'] as Map<String, dynamic>;
    final meta = v['meta'] as Map<String, dynamic>;
    final keys = await VaultKeys.derive(decodeBase64Url(v['masterKey'] as String));
    expect(keys.vaultId, v['vaultId']);
    expect(await keys.fileId(v['path'] as String), v['fileId']);
    expect(await keys.recoveryKey(), v['recoveryKey']);
    final plaintext = decodeBase64Url(chunk['plaintext'] as String);
    expect(await keys.chunkId(plaintext), chunk['id']);
    expect(await keys.openChunk(chunk['id'] as String, decodeBase64Url(chunk['sealed'] as String)), plaintext);
    expect(await keys.openMeta(v['fileId'] as String, meta['rev'] as int, meta['sealed'] as String), meta['json']);
  });

  test('matches the published test vectors for links', () async {
    final v = jsonDecode(File('../../docs/test-vectors.json').readAsStringSync()) as Map<String, dynamic>;
    final share = v['share'] as Map<String, dynamic>;
    final keys = await VaultKeys.derive(decodeBase64Url(v['masterKey'] as String));
    final secret = decodeBase64Url(Uri.parse(share['link'] as String).fragment);
    final link = await ShareKeys.derive(secret);
    expect([link.token, link.shareId], [share['token'], share['id']]);
    final content = share['content'] as Map<String, dynamic>, info = share['info'] as Map<String, dynamic>;
    expect(await link.openContent(content['sealed'] as String), content['json']);
    expect(await keys.openShareInfo(link.shareId, info['sealed'] as String), info['json']);
    await expectLater(keys.openShareInfo('x', info['sealed'] as String), throwsA(isA<DecryptionException>()));
  });

  test('matches the published test vectors of shared folders', () async {
    final vectors = jsonDecode(File('../../docs/test-vectors.json').readAsStringSync()) as Map<String, dynamic>;
    final v = vectors['folder'] as Map<String, dynamic>;
    final id = v['id'] as String;
    final [place, member, link, grant] = [
      for (final part in ['place', 'member', 'link', 'grant']) v[part] as Map<String, dynamic>,
    ];
    final keys = await VaultKeys.derive(decodeBase64Url(vectors['masterKey'] as String));
    final opened = await FolderPlace.open(keys, id, place['sealed'] as String);
    expect((opened.me, opened.path, opened.converted), ('Änne', 'Reisen/Rom', false));
    expect(opened.toJson(), place['json']);
    final folder = await VaultKeys.derive(opened.key!);
    expect(folder.vaultId, id);
    expect(await folder.openMemberName(member['id'] as String, member['sealed'] as String), member['name']);

    final parsed = FolderLink.tryParse(link['url'] as String)!;
    expect(await parsed.token(), link['token']);
    expect((await parsed.openKey(id, link['box'] as String)).key, opened.key);
    await expectLater(parsed.openKey('0' * 32, link['box'] as String), throwsA(isA<DecryptionException>()));

    final publicKey = grant['publicKey'] as String;
    final sealed = grant['sealed'] as String;
    final granted = await FolderGrant.openKey(id, grant['privateKey'] as String, publicKey, sealed);
    expect(granted.name, 'Rom');
    expect(granted.key, opened.key);
    expect(await FolderGrant.code(id, publicKey), grant['code']);
    final other = await FolderGrant.newKeyPair();
    await expectLater(
      FolderGrant.openKey(id, other.privateKey, other.publicKey, sealed),
      throwsA(isA<DecryptionException>()),
    );
  });

  test('a folder gets no name that leads elsewhere', () {
    for (final name in ['', '..', 'a/b', '.antasync-x', 'CON', 'x' * 101]) {
      expect(FolderKey(Uint8List(32), name).safeName, 'Shared folder', reason: name);
    }
    expect(FolderKey(Uint8List(32), 'Rom').safeName, 'Rom');
  });

  test('an invitation is recognized by its link', () {
    for (final text in [
      'https://example.org/join/#ABCDE-FGHIJ-KLMNO-PQRST',
      ' antasync:https://example.org/join/#abcde-fghij-klmno-pqrst\n',
    ]) {
      final invitation = Invitation.tryParse(text)!;
      expect('${invitation.server}', 'https://example.org');
      expect(invitation.code, 'ABCDE-FGHIJ-KLMNO-PQRST');
    }
    expect('${Invitation.tryParse('http://10.0.0.2:8484/join/#ABCDE')!.server}', 'http://10.0.0.2:8484');
    for (final text in [
      '',
      'ABCDE-FGHIJ-KLMNO-PQRST',
      'https://example.org/join/',
      'https://a:b@example.org/join/#ABCDE',
      'antasync1:abc',
    ]) {
      expect(Invitation.tryParse(text), isNull, reason: text);
    }
  });

  test('chunk ids cover chunks of any length', () async {
    final v = jsonDecode(File('../../docs/test-vectors.json').readAsStringSync()) as Map<String, dynamic>;
    final keys = await VaultKeys.derive(decodeBase64Url(v['masterKey'] as String));
    // Longer than the blocks in which webcrypto takes its input. The id was computed with another implementation.
    final bytes = [for (var i = 0; i < 10000; i++) i % 251];
    const id = 'WmzSoNWIXPlnEW81RQsieLYnnVjLWGReDe3xji_6YhE';
    expect(await keys.chunkId(Uint8List.fromList(bytes)), id);
    expect(await keys.chunkId(Uint8List.sublistView(Uint8List.fromList([9, ...bytes]), 1)), id);
  });

  test('metadata opens only for its own file and revision', () async {
    final keys = await VaultKeys.generate();
    final sealed = await keys.sealMeta('file', 3, '{}');
    expect(await keys.openMeta('file', 3, sealed), '{}');
    await expectLater(keys.openMeta('file', 4, sealed), throwsA(isA<DecryptionException>()));
    await expectLater(keys.openMeta('other', 3, sealed), throwsA(isA<DecryptionException>()));
  });

  test('a device name opens only for its own device', () async {
    final keys = await VaultKeys.generate();
    final sealed = await keys.sealDeviceName('a' * 32, 'Laptop');
    expect(await keys.openDeviceName('a' * 32, sealed), 'Laptop');
    await expectLater(keys.openDeviceName('b' * 32, sealed), throwsA(isA<DecryptionException>()));
  });

  test('altered or swapped chunks are rejected', () async {
    final keys = await VaultKeys.generate();
    final a = utf8.encode('a'), b = utf8.encode('b');
    final idA = await keys.chunkId(a), idB = await keys.chunkId(b);
    final sealed = await keys.sealChunk(idA, a);
    await expectLater(keys.openChunk(idB, sealed), throwsA(isA<DecryptionException>()));
    for (final i in [0, 12, sealed.length - 1]) {
      final altered = Uint8List.fromList(sealed)..[i] ^= 1;
      await expectLater(keys.openChunk(idA, altered), throwsA(isA<DecryptionException>()));
    }
    await expectLater(keys.openChunk(idA, Uint8List(5)), throwsA(isA<DecryptionException>()));
  });

  test('the recovery key survives sloppy typing but not mistakes', () async {
    final keys = await VaultKeys.generate();
    final text = await keys.recoveryKey();
    expect(await decodeRecoveryKey(text.toLowerCase().replaceAll('-', ' ')), keys.masterKey);
    final wrong = (text[0] == 'A' ? 'B' : 'A') + text.substring(1);
    await expectLater(decodeRecoveryKey(wrong), throwsFormatException);
    await expectLater(decodeRecoveryKey('ABC'), throwsFormatException);
  });

  test('pairing codes and server addresses are checked', () {
    for (final text in ['', 'https://example.org', 'antasync1:', 'antasync1:e30', 'antasync1:!!!']) {
      expect(() => PairingCode.decode(text), throwsFormatException, reason: text);
    }
    expect('${checkServerUrl(' https://a.example/sync/ ')}', 'https://a.example/sync');
    expect(() => checkServerUrl('ftp://a.example'), throwsFormatException);
    expect(isPlainHttp(Uri.parse('http://192.168.1.5')), isTrue);
    expect(isPlainHttp(Uri.parse('http://127.0.0.1:1')), isFalse);
    expect(isPlainHttp(Uri.parse('https://a.example')), isFalse);
  });

  test('unsafe paths are recognised', () {
    for (final path in ['', '/etc/passwd', '../x', 'a/../../x', 'a//b', './a', 'a/', 'a\u0000b']) {
      expect(isValidPath(path, windows: false), isFalse, reason: path);
    }
    expect(isValidPath(r'a\b', windows: false), isTrue);
    for (final path in [r'a\b', 'a:b', 'what?', 'a./b', 'a /b', 'b/NUL', 'com1.txt', 'aux .log', 'a\u0001']) {
      expect(isValidPath(path, windows: true), isFalse, reason: path);
    }
    for (final path in ['.hidden/a.b.c', 'console', 'com', 'Ärger & Co/ü [1].txt']) {
      expect(isValidPath(path, windows: true), isTrue, reason: path);
    }
    expect(isValidPath('..a/b..', windows: false), isTrue);
  });
}
