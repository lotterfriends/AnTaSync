import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:webcrypto/webcrypto.dart';

import 'manifest.dart';

/// Plaintext bytes per chunk. Part of the protocol: chunk ids depend on it.
const chunkSize = 4 * 1024 * 1024;

const _nonceLength = 12;
const _tagLength = 16;

/// How much longer something gets by encrypting it.
const sealOverhead = _nonceLength + _tagLength;

/// Data did not decrypt: it was altered, or belongs to another key, file or revision.
class DecryptionException implements Exception {
  DecryptionException(this.what);
  final String what;
  @override
  String toString() => 'DecryptionException: $what';
}

final _random = Random.secure();

Uint8List randomBytes(int length) =>
    Uint8List.fromList(List.generate(length, (_) => _random.nextInt(256), growable: false));

String encodeHex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// Throws a [FormatException] if [text] is not hexadecimal.
Uint8List decodeHex(String text) {
  if (text.length.isOdd || !RegExp(r'^[0-9a-f]*$').hasMatch(text)) throw const FormatException('Not hexadecimal');
  return Uint8List.fromList([for (var i = 0; i < text.length; i += 2) int.parse(text.substring(i, i + 2), radix: 16)]);
}

String encodeBase64Url(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

Uint8List decodeBase64Url(String text) => base64Url.decode(base64Url.normalize(text));

/// All keys of a vault, derived from its 256 bit master key.
///
/// Every purpose has its own key (HKDF-SHA256 with a distinct label), so no key is ever used with
/// two algorithms. The server learns only [vaultId], which does not reveal the master key.
class VaultKeys {
  VaultKeys._(
    this.masterKey,
    this.vaultId,
    this._pathKey,
    this._chunkIdKey,
    this._chunkKeyKey,
    this._metaKey,
    this._nameKey,
    this._shareInfoKey,
    this._folderKey,
    this._memberKey,
  );

  final Uint8List masterKey;
  final String vaultId;
  final HmacSecretKey _pathKey;
  final HmacSecretKey _chunkIdKey;
  final HmacSecretKey _chunkKeyKey;
  final AesGcmSecretKey _metaKey;
  final AesGcmSecretKey _nameKey;
  final AesGcmSecretKey _shareInfoKey;
  final AesGcmSecretKey _folderKey;
  final AesGcmSecretKey _memberKey;

  static Future<VaultKeys> generate() => derive(randomBytes(32));

  static Future<VaultKeys> derive(Uint8List masterKey) async {
    if (masterKey.length != 32) throw ArgumentError('The master key must have 32 bytes.');
    final hkdf = await HkdfSecretKey.importRawKey(masterKey);
    Future<Uint8List> sub(String label, int bytes) =>
        hkdf.deriveBits(bytes * 8, Hash.sha256, utf8.encode('antasync/v1'), utf8.encode(label));
    Future<HmacSecretKey> mac(String label) async => HmacSecretKey.importRawKey(await sub(label, 32), Hash.sha256);
    Future<AesGcmSecretKey> aes(String label) async => AesGcmSecretKey.importRawKey(await sub(label, 32));

    final id = await sub('vault-id', 16);
    return VaultKeys._(
      masterKey,
      encodeHex(id),
      await mac('path-id'),
      await mac('chunk-id'),
      await mac('chunk-key'),
      await aes('metadata'),
      await aes('device-name'),
      await aes('share-info'),
      await aes('folder'),
      await aes('folder-member'),
    );
  }

  /// The name the server knows a file by.
  Future<String> fileId(String path) async => encodeBase64Url(await _pathKey.signBytes(utf8.encode(path)));

  /// Keyed content hash. Equal chunks of a vault share an id, and so are stored once.
  Future<String> chunkId(Uint8List plaintext) async =>
      encodeBase64Url(await _chunkIdKey.signBytes(_FastBytes(plaintext)));

  /// Every chunk has its own key, derived from its id.
  Future<AesGcmSecretKey> _chunkKey(Uint8List id) async =>
      AesGcmSecretKey.importRawKey(await _chunkKeyKey.signBytes(id));

  /// Opens this one chunk, and nothing else. For links.
  Future<String> exportChunkKey(String chunkId) async =>
      encodeBase64Url(await _chunkKeyKey.signBytes(decodeBase64Url(chunkId)));

  Future<Uint8List> sealChunk(String chunkId, Uint8List plaintext) async {
    final id = decodeBase64Url(chunkId);
    return _seal(await _chunkKey(id), plaintext, id);
  }

  Future<Uint8List> openChunk(String chunkId, Uint8List sealed) async {
    final id = decodeBase64Url(chunkId);
    final plaintext = await _open(await _chunkKey(id), sealed, id, 'chunk');
    if (await this.chunkId(plaintext) != chunkId) throw DecryptionException('chunk');
    return plaintext;
  }

  /// Binding file id and revision stops the server from passing off one version as another.
  Uint8List _metaContext(String fileId, int rev) => utf8.encode('antasync/v1/meta\u0000$fileId\u0000$rev');

  Future<String> sealMeta(String fileId, int rev, String json) async =>
      encodeBase64Url(await _seal(_metaKey, utf8.encode(json), _metaContext(fileId, rev)));

  Future<String> openMeta(String fileId, int rev, String sealed) async =>
      utf8.decode(await _open(_metaKey, _decode(sealed, 'metadata'), _metaContext(fileId, rev), 'metadata'));

  /// Binding the device stops the server from swapping names, so that the wrong device gets locked out.
  Uint8List _nameContext(String deviceId) => utf8.encode('antasync/v1/device-name\u0000$deviceId');

  Future<String> sealDeviceName(String deviceId, String name) async =>
      encodeBase64Url(await _seal(_nameKey, utf8.encode(name), _nameContext(deviceId)));

  Future<String> openDeviceName(String deviceId, String sealed) async =>
      utf8.decode(await _open(_nameKey, _decode(sealed, 'device name'), _nameContext(deviceId), 'device name'));

  Uint8List _shareContext(String shareId) => utf8.encode('antasync/v1/share-info\u0000$shareId');

  Future<String> sealShareInfo(String shareId, String json) async =>
      encodeBase64Url(await _seal(_shareInfoKey, utf8.encode(json), _shareContext(shareId)));

  Future<String> openShareInfo(String shareId, String sealed) async =>
      utf8.decode(await _open(_shareInfoKey, _decode(sealed, 'link'), _shareContext(shareId), 'link'));

  /// What the devices of this vault know about a shared folder, with its key.
  Future<String> sealFolder(String folderId, String json) async =>
      encodeBase64Url(await _seal(_folderKey, utf8.encode(json), utf8.encode('antasync/v1/folder\u0000$folderId')));

  Future<String> openFolder(String folderId, String sealed) async => utf8.decode(
    await _open(_folderKey, _decode(sealed, 'folder'), utf8.encode('antasync/v1/folder\u0000$folderId'), 'folder'),
  );

  /// The name of a member, with the keys of the shared folder. Bound to the member, like that of a device.
  Uint8List _memberContext(String memberId) => utf8.encode('antasync/v1/folder-member\u0000$memberId');

  Future<String> sealMemberName(String memberId, String name) async =>
      encodeBase64Url(await _seal(_memberKey, utf8.encode(name), _memberContext(memberId)));

  Future<String> openMemberName(String memberId, String sealed) async =>
      utf8.decode(await _open(_memberKey, _decode(sealed, 'member name'), _memberContext(memberId), 'member name'));

  /// Opens and checks the metadata of a version, as docs/PROTOCOL.md asks for. Throws a [DecryptionException]
  /// if they were altered, belong to another file or revision, or are not understood.
  Future<Manifest> openManifest(String fileId, int rev, String sealed) async {
    try {
      final manifest = Manifest.fromJson(await openMeta(fileId, rev, sealed));
      if (await this.fileId(manifest.path) != fileId) throw DecryptionException('metadata');
      return manifest;
    } on FormatException {
      throw DecryptionException('metadata');
    }
  }

  /// The master key in a form to write down: base32 with a checksum, in groups of five.
  Future<String> recoveryKey() async {
    final check = await Hash.sha256.digestBytes(masterKey);
    final text = _base32Encode([...masterKey, check[0], check[1]]);
    return [for (var i = 0; i < text.length; i += 5) text.substring(i, min(i + 5, text.length))].join('-');
  }
}

/// The keys of a link for downloads. They come from its random [secret] and have nothing to do with those of the vault.
class ShareKeys {
  ShareKeys._(this.secret, this.token, this.shareId, this._contentKey);

  final Uint8List secret;

  /// Whoever has the link shows this to the server.
  final String token;

  /// What the server knows the link by: the hash of [token].
  final String shareId;
  final AesGcmSecretKey _contentKey;

  static Future<ShareKeys> generate() => derive(randomBytes(32));

  static Future<ShareKeys> derive(Uint8List secret) async {
    final hkdf = await HkdfSecretKey.importRawKey(secret);
    Future<Uint8List> sub(String label) =>
        hkdf.deriveBits(256, Hash.sha256, utf8.encode('antasync/v1'), utf8.encode(label));
    final token = encodeBase64Url(await sub('share-access'));
    return ShareKeys._(
      secret,
      token,
      encodeBase64Url(await Hash.sha256.digestBytes(utf8.encode(token))),
      await AesGcmSecretKey.importRawKey(await sub('share-content')),
    );
  }

  static final _context = utf8.encode('antasync/v1/share');

  Future<String> sealContent(String json) async =>
      encodeBase64Url(await _seal(_contentKey, utf8.encode(json), _context));

  Future<String> openContent(String sealed) async =>
      utf8.decode(await _open(_contentKey, _decode(sealed, 'link'), _context, 'link'));
}

/// Derives a key for [seal] and [open] from a secret, and [length] bytes for other uses.
Future<Uint8List> deriveBytes(Uint8List secret, List<int> label, [int length = 32]) async =>
    (await HkdfSecretKey.importRawKey(secret)).deriveBits(length * 8, Hash.sha256, utf8.encode('antasync/v1'), label);

Future<String> seal(Uint8List key, String text, String context) async =>
    encodeBase64Url(await _seal(await AesGcmSecretKey.importRawKey(key), utf8.encode(text), utf8.encode(context)));

Future<String> open(Uint8List key, String sealed, String context) async => utf8.decode(
  await _open(await AesGcmSecretKey.importRawKey(key), _decode(sealed, 'key'), utf8.encode(context), 'key'),
);

/// Bytes that webcrypto can hash quickly. It takes its input apart with `skip(…).take(…)`, which for a [Uint8List]
/// yields byte after byte. Here both return a view, which is copied at once. That makes it several times faster.
class _FastBytes extends ListBase<int> {
  _FastBytes(this._bytes);
  final Uint8List _bytes;

  @override
  int get length => _bytes.length;
  @override
  set length(int value) => throw UnsupportedError('Read only');
  @override
  int operator [](int index) => _bytes[index];
  @override
  void operator []=(int index, int value) => throw UnsupportedError('Read only');
  @override
  Iterable<int> skip(int count) => _FastBytes(Uint8List.sublistView(_bytes, min(count, length)));
  @override
  Iterable<int> take(int count) => Uint8List.sublistView(_bytes, 0, min(count, length));
}

Uint8List _decode(String text, String what) {
  try {
    return decodeBase64Url(text);
  } on FormatException {
    throw DecryptionException(what);
  }
}

Future<Uint8List> _seal(AesGcmSecretKey key, Uint8List plaintext, Uint8List context) async {
  final nonce = randomBytes(_nonceLength);
  final sealed = await key.encryptBytes(plaintext, nonce, additionalData: context);
  return Uint8List(_nonceLength + sealed.length)
    ..setAll(0, nonce)
    ..setAll(_nonceLength, sealed);
}

Future<Uint8List> _open(AesGcmSecretKey key, Uint8List sealed, Uint8List context, String what) async {
  if (sealed.length < _nonceLength + _tagLength) throw DecryptionException(what);
  try {
    return await key.decryptBytes(
      Uint8List.sublistView(sealed, _nonceLength),
      Uint8List.sublistView(sealed, 0, _nonceLength),
      additionalData: context,
    );
  } on OperationError {
    throw DecryptionException(what);
  }
}

/// Reads a key written by [VaultKeys.recoveryKey]. Throws a [FormatException] if it was mistyped.
Future<Uint8List> decodeRecoveryKey(String text) async {
  final bytes = _base32Decode(text.toUpperCase().replaceAll(RegExp(r'[\s-]'), ''));
  if (bytes.length != 34) throw const FormatException('Wrong length');
  final key = Uint8List.sublistView(bytes, 0, 32);
  final check = await Hash.sha256.digestBytes(key);
  if (check[0] != bytes[32] || check[1] != bytes[33]) throw const FormatException('Wrong checksum');
  return key;
}

const _alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';

String _base32Encode(List<int> bytes) {
  final out = StringBuffer();
  var buffer = 0, bits = 0;
  for (final byte in bytes) {
    buffer = (buffer << 8 | byte) & 0xfff;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out.write(_alphabet[buffer >> bits & 31]);
    }
  }
  if (bits > 0) out.write(_alphabet[buffer << (5 - bits) & 31]);
  return out.toString();
}

Uint8List _base32Decode(String text) {
  final out = BytesBuilder();
  var buffer = 0, bits = 0;
  for (final char in text.split('')) {
    final value = _alphabet.indexOf(char);
    if (value < 0) throw FormatException('Unexpected character', char);
    buffer = (buffer << 5 | value) & 0xfff;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      out.addByte(buffer >> bits & 255);
    }
  }
  return out.toBytes();
}
