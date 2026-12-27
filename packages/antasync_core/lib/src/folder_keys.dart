import 'dart:convert';
import 'dart:typed_data';

import 'package:webcrypto/webcrypto.dart';

import 'api.dart';
import 'crypto.dart';
import 'manifest.dart';

/// What lets others into a shared folder: a link such as `https://example.org/folder/#…`. The part behind the `#` is not
/// sent to the server when the link is opened.
class FolderLink {
  const FolderLink({required this.server, required this.secret, this.byEmail = false});

  final Uri server;

  /// Opens the key of the folder. If the server sent the link by email, it has only the right to ask the owner.
  final String secret;
  final bool byEmail;

  @override
  String toString() => '$server/folder/#${byEmail ? 'm.' : ''}$secret';

  /// Null if [text] is not such a link.
  static FolderLink? tryParse(String text) {
    final match = RegExp(r'^\s*(?:antasync:)?(https?://[^\s#?]+)/folder/?#(m\.)?([\w-]{43})\s*$').firstMatch(text);
    if (match == null) return null;
    try {
      return FolderLink(server: checkServerUrl(match[1]!), secret: match[3]!, byEmail: match[2] != null);
    } on FormatException {
      return null;
    }
  }

  /// What the server recognizes the link by.
  Future<String> token() async =>
      byEmail ? secret : encodeBase64Url(await deriveBytes(decodeBase64Url(secret), utf8.encode('folder-access')));

  Future<Uint8List> _key() => deriveBytes(decodeBase64Url(secret), utf8.encode('folder-key'));

  Future<String> sealKey(String folderId, FolderKey key) async =>
      seal(await _key(), key.toJson(), 'antasync/v1/folder-link\u0000$folderId');

  Future<FolderKey> openKey(String folderId, String box) async =>
      FolderKey.check(folderId, await open(await _key(), box, 'antasync/v1/folder-link\u0000$folderId'));
}

/// The master key of a shared folder and its name, for someone who gets in.
class FolderKey {
  const FolderKey(this.key, this.name);

  final Uint8List key;
  final String name;

  String toJson() => jsonEncode({'key': encodeBase64Url(key), 'name': name});

  /// Throws a [DecryptionException] if the key does not belong to the folder. Otherwise the server could pass off one
  /// folder as another.
  static Future<FolderKey> check(String folderId, String text) async {
    try {
      final json = jsonDecode(text) as Map<String, Object?>;
      final key = decodeBase64Url(json['key'] as String);
      if ((await VaultKeys.derive(key)).vaultId != folderId) throw DecryptionException('folder');
      return FolderKey(key, json['name'] as String);
    } on FormatException {
      throw DecryptionException('folder');
    } on TypeError {
      throw DecryptionException('folder');
    } on ArgumentError {
      throw DecryptionException('folder');
    }
  }

  /// The name, if a folder can have it on every system. It comes from someone else.
  String get safeName =>
      !name.contains('/') && name.length <= 100 && isValidPath(name, windows: true) && !isIgnoredName(name)
      ? name
      : 'Shared folder';
}

/// How the owner hands the key of a folder to someone who was invited by email: encrypted for a key pair that was made for
/// just this. ECDH with P-256.
abstract final class FolderGrant {
  static Future<({String privateKey, String publicKey})> newKeyPair() async {
    final pair = await EcdhPrivateKey.generateKey(EllipticCurve.p256);
    return (
      privateKey: encodeBase64Url(await pair.privateKey.exportPkcs8Key()),
      publicKey: encodeBase64Url(await pair.publicKey.exportRawKey()),
    );
  }

  static Future<Uint8List> _shared(
    EcdhPrivateKey mine,
    String theirs,
    String folderId,
    String sender,
    String receiver,
  ) async {
    final EcdhPublicKey public;
    try {
      public = await EcdhPublicKey.importRawKey(decodeBase64Url(theirs), EllipticCurve.p256);
    } on FormatException {
      throw DecryptionException('public key');
    }
    final secret = await mine.deriveBits(256, public);
    return deriveBytes(secret, utf8.encode('folder-grant\u0000$folderId\u0000$sender\u0000$receiver'));
  }

  static String _context(String folderId) => 'antasync/v1/folder-grant\u0000$folderId';

  /// Two values, separated by a dot in the JSON of the protocol: the public key of the sender, and the box.
  static Future<String> sealKey(String folderId, String receiver, FolderKey key) async {
    final pair = await EcdhPrivateKey.generateKey(EllipticCurve.p256);
    final sender = encodeBase64Url(await pair.publicKey.exportRawKey());
    final secret = await _shared(pair.privateKey, receiver, folderId, sender, receiver);
    final box = await seal(secret, key.toJson(), _context(folderId));
    return encodeBase64Url(utf8.encode(jsonEncode({'publicKey': sender, 'box': box})));
  }

  static Future<FolderKey> openKey(String folderId, String privateKey, String publicKey, String grant) async {
    try {
      final json = jsonDecode(utf8.decode(decodeBase64Url(grant))) as Map<String, Object?>;
      final sender = json['publicKey'] as String;
      final mine = await EcdhPrivateKey.importPkcs8Key(decodeBase64Url(privateKey), EllipticCurve.p256);
      final secret = await _shared(mine, sender, folderId, sender, publicKey);
      return await FolderKey.check(folderId, await open(secret, json['box'] as String, _context(folderId)));
    } on FormatException {
      throw DecryptionException('grant');
    } on TypeError {
      throw DecryptionException('grant');
    }
  }

  /// A number that both sides can compare. It is the same if the server has passed on the real public key, for the real
  /// folder. 64 bits, because the server could look for a key pair with the same number.
  static Future<String> code(String folderId, String publicKey) async {
    final digest = await Hash.sha256.digestBytes([
      ...utf8.encode('antasync/v1/folder-code\u0000$folderId\u0000'),
      ...decodeBase64Url(publicKey),
    ]);
    final number = digest.take(8).fold(BigInt.zero, (sum, byte) => (sum << 8) | BigInt.from(byte));
    final digits = '$number'.padLeft(20, '0');
    return [for (var i = 0; i < 20; i += 5) digits.substring(i, i + 5)].join(' ');
  }
}

/// What the devices of a vault know about a shared folder. The server keeps it for them, encrypted with the key of the vault.
class FolderPlace {
  const FolderPlace({
    required this.me,
    this.key,
    this.path = '',
    this.converted = false,
    this.privateKey = '',
    this.publicKey = '',
  });

  /// Null as long as the owner has not let this vault in.
  final Uint8List? key;

  /// Where the folder is, in the synced folder.
  final String path;

  /// Whether the folder was there before it was shared, so that its files are the ones that every device already has.
  final bool converted;

  /// The name of this user, for the others.
  final String me;

  /// Only while waiting for the owner. See [FolderGrant].
  final String privateKey, publicKey;

  FolderPlace at(String path) => FolderPlace(me: me, key: key, path: path);

  String toJson() => jsonEncode({
    'me': me,
    if (key case final key?) ...{'key': encodeBase64Url(key), 'path': path},
    if (converted) 'converted': true,
    if (key == null) ...{'privateKey': privateKey, 'publicKey': publicKey},
  });

  /// Throws a [DecryptionException] if it makes no sense.
  static Future<FolderPlace> open(VaultKeys keys, String folderId, String sealed) async {
    try {
      final json = jsonDecode(await keys.openFolder(folderId, sealed)) as Map<String, Object?>;
      final key = json['key'] as String?;
      return FolderPlace(
        me: json['me'] as String,
        key: key == null ? null : decodeBase64Url(key),
        path: json['path'] as String? ?? '',
        converted: json['converted'] == true,
        privateKey: json['privateKey'] as String? ?? '',
        publicKey: json['publicKey'] as String? ?? '',
      );
    } on FormatException {
      throw DecryptionException('folder');
    } on TypeError {
      throw DecryptionException('folder');
    }
  }
}
