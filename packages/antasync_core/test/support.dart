import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:antasync_core/antasync_core.dart';
import 'package:antasync_core/src/crypto.dart';
import 'package:antasync_core/src/files.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:webcrypto/webcrypto.dart';

const setupToken = 'setup-token-for-the-tests';

/// The real server, on a random port. Needs Node.js 26 as `node`, or named by `$NODE`.
class TestServer {
  TestServer._(this._process, this.url, this.dataDir);

  Process _process;
  final Uri url;
  final Directory dataDir;

  static Future<TestServer> start({String? adminPassword}) async {
    final socket = await ServerSocket.bind('127.0.0.1', 0);
    final port = socket.port;
    await socket.close();
    final dir = Directory.systemTemp.createTempSync('antasync-server-');
    return TestServer._(await _spawn(port, dir, adminPassword), Uri.parse('http://127.0.0.1:$port'), dir);
  }

  static Future<Process> _spawn(int port, Directory dir, [String? adminPassword]) async {
    final process = await Process.start(
      Platform.environment['NODE'] ?? 'node',
      [p.normalize(p.absolute('../../server/src/main.ts'))],
      environment: {
        'ANTASYNC_DATA': dir.path,
        'ANTASYNC_PORT': '$port',
        'ANTASYNC_SETUP_TOKEN': setupToken,
        'ANTASYNC_ADMIN_PASSWORD': ?adminPassword,
      },
    );
    process.stderr.listen(stderr.add);
    await process.stdout.transform(utf8.decoder).firstWhere((text) => text.contains('listening'));
    return process;
  }

  Future<void> stop() async {
    _process.kill(ProcessSignal.sigkill);
    await _process.exitCode;
  }

  /// Limits a vault while the server runs, as its operator would.
  void setQuota(String vaultId, int bytes) {
    final result = Process.runSync(
      Platform.environment['NODE'] ?? 'node',
      [p.normalize(p.absolute('../../server/src/main.ts')), 'quota', vaultId, '${bytes / 1e9}'],
      environment: {'ANTASYNC_DATA': dataDir.path},
    );
    if (result.exitCode != 0) throw StateError('${result.stderr}');
  }

  /// What the server does before it sends an invitation to a shared folder by email.
  Future<void> addEmailInvite(String folderId, String token, String email) async {
    final hash = encodeHex(await Hash.sha256.digestBytes(utf8.encode(token)));
    final now = DateTime.now().millisecondsSinceEpoch;
    _change(
      'INSERT INTO folder_invites (id, folder_id, token_hash, box, email, created_at, expires_at) '
      "VALUES (lower(hex(randomblob(16))), ?, ?, '', ?, ?, ?)",
      [folderId, hash, email, now, now + 1000 * 60],
    );
  }

  /// Someone whose client sends no real public key.
  void addBrokenMember(String folderId, String vaultId) => _change(
    'INSERT INTO folder_members (folder_id, vault_id, member_id, active, sealed, enc_name, public_key, grant_box, email, '
    "created_at) VALUES (?, ?, '${'b' * 32}', 0, 'A', '', 'A', '', 'eve@example.org', 1)",
    [folderId, vaultId],
  );

  /// Lets a vault in or locks it, as the operator would.
  void setApproved(String vaultId, bool approved) =>
      _change('UPDATE vaults SET approved = ? WHERE id = ?', [approved ? 1 : 0, vaultId]);

  void _change(String sql, List<Object?> values) {
    final db = sqlite3.open(p.join(dataDir.path, 'antasync.db'));
    try {
      db.execute(sql, values);
    } finally {
      db.close();
    }
  }

  Future<void> restart() async => _process = await _spawn(url.port, dataDir);
}

/// A device with its own folder, configuration and state.
class TestDevice {
  TestDevice._(this.vault, this.store, this.home);

  final Vault vault;
  final ConfigStore store;
  final Directory home;

  /// A folder where `a` and `A` are the same file, as on Android, or null if there is none. On Linux it has to be
  /// named by `$CASELESS_DIR`, for example on an exFAT drive. The CI prepares one, see `ci.yml`.
  static final Directory? caseless = [
    if (Platform.environment['CASELESS_DIR'] case final path?) Directory(path),
    Directory.systemTemp,
  ].where((dir) => LocalFolder(dir.path).detectCaseInsensitive()).firstOrNull;

  static Future<TestDevice> _setUp(
    String name,
    Future<Vault> Function(ConfigStore, String folder) open, {
    Directory? parent,
  }) async {
    final home = (parent ?? Directory.systemTemp).createTempSync('antasync-$name-');
    addTearDown(() => home.deleteSync(recursive: true));
    final store = ConfigStore(p.join(home.path, 'config'));
    final vault = await open(store, p.join(home.path, 'files'));
    addTearDown(vault.close);
    return TestDevice._(vault, store, home);
  }

  static Future<TestDevice> first(TestServer server, String name) => _setUp(
    name,
    (store, folder) =>
        Vault.create(store, server: server.url, setupToken: setupToken, deviceName: name, folder: folder),
  );

  Future<TestDevice> pair(String name, {Directory? parent}) async {
    final code = PairingCode.decode((await vault.createPairingCode()).code.encode());
    return _setUp(
      name,
      (store, folder) => Vault.join(store, code: code, deviceName: name, folder: folder),
      parent: parent,
    );
  }

  Future<SyncReport> sync({bool allowMassDeletion = false}) async {
    final engine = vault.engine();
    try {
      return await engine.sync(allowMassDeletion: allowMassDeletion);
    } finally {
      engine.close();
    }
  }

  File file(String path) => File(p.join(vault.config.folder, path));

  void write(String path, String text) => file(path)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(text);

  /// The content of a file that may come and go at any time.
  String? read(String path) {
    try {
      return file(path).readAsStringSync();
    } on FileSystemException {
      return null;
    }
  }

  /// Renames a file or folder, also if only the case changes. Linux needs two steps for that.
  void rename(String from, String to) {
    final between = p.join(home.path, 'between');
    if (FileSystemEntity.isDirectorySync(file(from).path)) {
      Directory(file(from).path).renameSync(between);
      Directory(between).renameSync(file(to).path);
    } else {
      file(from).renameSync(between);
      File(between).renameSync(file(to).path);
    }
  }

  void delete(String path) => file(path).deleteSync();

  /// Everything in the folder, hidden leftovers included.
  Map<String, String> get contents => {
    for (final f in Directory(vault.config.folder).listSync(recursive: true, followLinks: false).whereType<File>())
      p.split(p.relative(f.path, from: vault.config.folder)).join('/'): f.readAsStringSync(),
  };
}

/// Opens a chunk like somebody who got its key through a link, without the keys of the vault.
Future<Uint8List> openWithKey(String id, String key, Uint8List sealed) async {
  final aes = await AesGcmSecretKey.importRawKey(decodeBase64Url(key));
  return aes.decryptBytes(
    Uint8List.sublistView(sealed, 12),
    Uint8List.sublistView(sealed, 0, 12),
    additionalData: decodeBase64Url(id),
  );
}
