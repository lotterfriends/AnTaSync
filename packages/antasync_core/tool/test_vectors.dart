import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync_core/src/crypto.dart';
import 'package:antasync_core/src/manifest.dart';
import 'package:antasync_core/src/pairing.dart';

/// Writes docs/test-vectors.json. Run it only when the protocol changes: nonces are random, so the
/// sealed values differ every time.
Future<void> main() async {
  final keys = await VaultKeys.derive(Uint8List.fromList(List.generate(32, (i) => i)));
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
  final vectors = {
    'masterKey': encodeBase64Url(keys.masterKey),
    'vaultId': keys.vaultId,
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
