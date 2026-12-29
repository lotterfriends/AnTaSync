import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync_core/src/cpace.dart';
import 'package:antasync_core/src/crypto.dart';
import 'package:antasync_core/src/manifest.dart';
import 'package:antasync_core/src/pairing.dart';
import 'package:webcrypto/webcrypto.dart';

/// Writes docs/test-vectors.json. Run it only when the protocol changes: nonces are random, so the
/// sealed values differ every time.
Future<void> main() async {
  final keys = await VaultKeys.derive(Uint8List.fromList(List.generate(32, (i) => i)));
  // Only the page for users needs this one.
  final hkdf = await HkdfSecretKey.importRawKey(keys.masterKey);
  final loginKey = await hkdf.deriveBits(256, Hash.sha256, utf8.encode('antasync/v1'), utf8.encode('login'));
  const deviceId = '000102030405060708090a0b0c0d0e0f';
  const path = 'Dokumente/Grüße.txt';
  final fileId = await keys.fileId(path);
  final plaintext = utf8.encode('Hallo AnTaSync');
  final chunkId = await keys.chunkId(plaintext);
  final manifest = Manifest(
    path: path,
    size: plaintext.length,
    modifiedMs: 1766725200000,
    chunks: [chunkId],
    device: 'Laptop',
  ).toJson();
  final share = await ShareKeys.derive(Uint8List.fromList(List.generate(32, (i) => 255 - i)));
  final shareInfo = jsonEncode({'secret': encodeBase64Url(share.secret), 'path': path});
  final shareContent = jsonEncode({
    'name': 'Grüße.txt',
    'expires': 4102444800000,
    'files': [
      {
        'path': 'Grüße.txt',
        'size': plaintext.length,
        'modified': 1766725200000,
        'chunks': [
          [chunkId, await keys.exportChunkKey(chunkId)],
        ],
      },
    ],
  });
  final vectors = {
    'masterKey': encodeBase64Url(keys.masterKey),
    'vaultId': keys.vaultId,
    'loginKey': encodeBase64Url(loginKey),
    'recoveryKey': await keys.recoveryKey(),
    'path': path,
    'fileId': fileId,
    'chunk': {
      'plaintext': encodeBase64Url(plaintext),
      'id': chunkId,
      'sealed': encodeBase64Url(await keys.sealChunk(chunkId, plaintext)),
    },
    'meta': {'rev': 7, 'json': manifest, 'sealed': await keys.sealMeta(fileId, 7, manifest)},
    'deviceName': {'deviceId': deviceId, 'name': 'Laptop', 'sealed': await keys.sealDeviceName(deviceId, 'Laptop')},
    'share': {
      'link': 'https://sync.example.org/share/#${encodeBase64Url(share.secret)}',
      'token': share.token,
      'id': share.shareId,
      'content': {'json': shareContent, 'sealed': await share.sealContent(shareContent)},
      'info': {'json': shareInfo, 'sealed': await keys.sealShareInfo(share.shareId, shareInfo)},
    },
    'pairing': {
      'server': 'https://sync.example.org',
      'invite': 'einladung',
      'code': PairingCode(
        server: Uri.parse('https://sync.example.org'),
        masterKey: keys.masterKey,
        invite: 'einladung',
      ).encode(),
    },
    'shortCode': await _shortCode(keys.masterKey),
  };
  final file = File.fromUri(Platform.script.resolve('../../../docs/test-vectors.json'));
  file.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(vectors)}\n');
}

/// Pairing with the code 482-913-057. The secrets are PKCS #8.
Future<Map<String, Object?>> _shortCode(Uint8List masterKey) async {
  const id = '000102030405060708090a0b0c0d0e0f';
  final sid = decodeHex(id);
  final generator = await CPace.generator(utf8.encode('913057'), utf8.encode('antasync/v1/pair'), sid);
  final secrets = [for (var i = 0; i < 2; i++) (await EcdhPrivateKey.generateKey(EllipticCurve.p256)).privateKey];
  final [old, young] = [for (final secret in secrets) await CPace.withScalar(secret, generator, sid)];
  final key = await old.key(theirs: young.share, initiator: old.share, responder: young.share);
  final request = jsonEncode({'name': 'Phone'});
  final answer = jsonEncode({'k': encodeBase64Url(masterKey), 'i': 'einladung'});
  final requestKey = await deriveBytes(key, utf8.encode('pair-request'));
  final answerKey = await deriveBytes(key, utf8.encode('pair-answer'));
  return {
    'code': '482-913-057',
    'pairingId': id,
    'generator': encodeBase64Url(generator),
    'old': {'secret': encodeBase64Url(await secrets[0].exportPkcs8Key()), 'share': encodeBase64Url(old.share)},
    'new': {'secret': encodeBase64Url(await secrets[1].exportPkcs8Key()), 'share': encodeBase64Url(young.share)},
    'key': encodeBase64Url(key),
    'request': {'json': request, 'box': await seal(requestKey, request, 'antasync/v1/pair-request\u0000$id')},
    'answer': {'json': answer, 'box': await seal(answerKey, answer, 'antasync/v1/pair-answer\u0000$id')},
  };
}
