import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
  };
  final file = File.fromUri(Platform.script.resolve('../../../docs/test-vectors.json'));
  file.writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(vectors)}\n');
}
