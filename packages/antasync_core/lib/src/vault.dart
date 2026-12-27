import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'api.dart';
import 'config.dart';
import 'crypto.dart';
import 'engine.dart';
import 'file_manager.dart';
import 'files.dart';
import 'manifest.dart';
import 'pairing.dart';
import 'state.dart';

typedef VaultDevice = ({String id, String name, DateTime createdAt, DateTime lastSeen, bool isThis});
typedef FileVersion = ({int rev, Manifest manifest, DateTime createdAt});

/// The versions of a file, newest first. [versioned] tells whether older ones are kept, or is null if the server is too old
/// for a choice.
typedef FileHistory = ({List<FileVersion> versions, bool? versioned});

/// A link for downloads. [path] and [link] are null if the server altered what it keeps about it.
typedef SharedLink = ({String id, String? path, bool isFolder, Uri? link, DateTime createdAt, DateTime? expiresAt});

/// What should be shared differs from what the server has.
class NotSyncedException implements Exception {
  NotSyncedException(this.path);

  /// The first file that is not in sync.
  final String path;
}

/// The server has never had this file.
class NotOnServerException implements Exception {}

/// Everything around a vault except the sync itself: setting up, devices, older versions.
class Vault {
  Vault._(this.config, this.keys, this._store) : _api = Api(config.server, config.token);

  final DeviceConfig config;
  final VaultKeys keys;
  final ConfigStore _store;
  final Api _api;

  /// The vault this device belongs to, or null before the setup.
  static Future<Vault?> open(ConfigStore store) async {
    final config = store.load();
    return config == null ? null : Vault._(config, await VaultKeys.derive(config.masterKey), store);
  }

  /// Starts a new vault on [server] with a freshly generated key.
  static Future<Vault> create(
    ConfigStore store, {
    required Uri server,
    required String setupToken,
    required String deviceName,
    required String folder,
  }) async => _register(
    store,
    server,
    await VaultKeys.generate(),
    deviceName,
    folder,
    (api, keys, id, name) => api.createVault(setupToken, keys.vaultId, id, name),
  );

  /// Adds this device to an existing vault, with a code from another device or the recovery key.
  static Future<Vault> join(
    ConfigStore store, {
    required PairingCode code,
    required String deviceName,
    required String folder,
  }) async => _register(
    store,
    code.server,
    await VaultKeys.derive(code.masterKey),
    deviceName,
    folder,
    (api, keys, id, name) => api.join(code.invite, keys.vaultId, id, name),
  );

  static Future<Vault> _register(
    ConfigStore store,
    Uri server,
    VaultKeys keys,
    String deviceName,
    String folder,
    Future<String> Function(Api, VaultKeys, String deviceId, String encName) register,
  ) async {
    if (store.load() != null) throw StateError('This device already belongs to a vault.');
    final path = p.normalize(p.absolute(folder));
    store.checkFolder(path);
    Directory(path).createSync(recursive: true);
    final api = Api(server);
    try {
      await api.checkHealth();
      final deviceId = encodeHex(randomBytes(16));
      final token = await register(api, keys, deviceId, await keys.sealDeviceName(deviceId, deviceName));
      // Leftover state of another vault would be taken for deleted files.
      store.delete();
      final config = DeviceConfig(
        server: server,
        masterKey: keys.masterKey,
        deviceId: deviceId,
        token: token,
        deviceName: deviceName,
        folder: path,
      );
      store.save(config);
      return Vault._(config, keys, store);
    } finally {
      api.close();
    }
  }

  void close() => _api.close();

  SyncEngine engine({void Function(SyncProgress)? onProgress}) =>
      SyncEngine(config: config, keys: keys, statePath: _store.statePath, onProgress: onProgress);

  Future<({PairingCode code, DateTime expiresAt})> createPairingCode() async {
    final invite = await _api.createInvite();
    return (
      code: PairingCode(server: config.server, masterKey: keys.masterKey, invite: invite.invite),
      expiresAt: invite.expiresAt,
    );
  }

  Future<List<VaultDevice>> devices() async => [
    for (final d in await _api.devices())
      (
        id: d.deviceId,
        name: await _deviceName(d),
        createdAt: d.createdAt,
        lastSeen: d.lastSeen,
        isThis: d.deviceId == config.deviceId,
      ),
  ];

  Future<String> _deviceName(RemoteDevice device) async {
    try {
      return await keys.openDeviceName(device.deviceId, device.encName);
    } on DecryptionException {
      return 'Unknown device';
    }
  }

  /// Also withdraws all open pairing codes.
  Future<void> removeDevice(String id) => _api.removeDevice(id);

  /// Signs this device off and forgets the vault. The synced files stay where they are.
  Future<void> leave() async {
    try {
      await _api.removeDevice(config.deviceId);
    } on AuthException {
      // Already removed from another device.
    }
    forget();
  }

  /// Erases the whole vault on the server, for all devices, and forgets it here. The synced files stay
  /// where they are, on every device. Cannot be undone.
  Future<void> deleteFromServer() async {
    await _api.deleteVault(keys.vaultId);
    forget();
  }

  /// Forgets the vault without telling the server.
  void forget() {
    close();
    _store.delete();
  }

  /// Forgets what was synced so far. The next sync compares everything again and deletes nothing.
  void resetState() {
    final state = SyncState(_store.statePath);
    try {
      state.reset();
    } finally {
      state.close();
    }
  }

  FileManager get files => FileManager(config.folder, _store.statePath);

  /// Syncs another folder from now on. No sync may be running.
  ///
  /// With [move], the files go along, which needs a [folder] that is missing or empty. Without it,
  /// whatever is in the new folder is merged with the vault, and the old folder stays as it is.
  Vault changeFolder(String folder, {required bool move}) {
    final from = config.folder;
    final to = p.normalize(p.absolute(folder));
    if (p.equals(from, to)) return this;
    if (p.isWithin(from, to) || p.isWithin(to, from)) throw FileOperationException(FileOperationError.intoItself);
    _store.checkFolder(to);
    if (move) {
      final target = Directory(to);
      if (target.existsSync()) {
        if (!isEmptyFolder(to)) throw FileOperationException(FileOperationError.exists);
        target.deleteSync();
      } else {
        target.parent.createSync(recursive: true);
      }
      try {
        Directory(from).renameSync(to);
      } on FileSystemException {
        target.createSync();
        rethrow;
      }
    } else {
      Directory(to).createSync(recursive: true);
      // Compared with the old state, everything missing in the new folder would look deleted.
      resetState();
    }
    final changed = config.withFolder(to);
    _store.save(changed);
    close();
    return Vault._(changed, keys, _store);
  }

  static bool isEmptyFolder(String path) => !Directory(path).existsSync() || Directory(path).listSync().isEmpty;

  /// All files known to the vault, deleted ones included.
  List<Manifest> knownFiles() {
    final state = SyncState(_store.statePath);
    try {
      return [for (final remote in state.remotes().values) remote.manifest]..sort((a, b) => a.path.compareTo(b.path));
    } finally {
      state.close();
    }
  }

  Future<StorageUsage> usage() => _api.usage();

  /// Makes room on the server: older versions and deleted files cannot be restored afterwards.
  Future<void> deleteOldVersions() => _api.deleteOldVersions();

  /// The versions the server still holds.
  Future<FileHistory> history(String path) async {
    final fileId = await keys.fileId(path);
    final versions = <FileVersion>[];
    final answer = await _api.history(fileId);
    for (final v in answer.versions) {
      try {
        versions.add((rev: v.rev, manifest: await keys.openManifest(fileId, v.rev, v.meta), createdAt: v.createdAt));
      } on DecryptionException {
        // The others can still be restored.
      }
    }
    return (versions: versions, versioned: answer.versioned);
  }

  /// Decides, for all devices, whether the server keeps older versions of a file. If not, it deletes those it has. Only
  /// the last content before a deletion is still kept for a while.
  Future<void> setVersioned(String path, bool versioned) async {
    try {
      await _api.setVersioned(await keys.fileId(path), versioned);
    } on ApiException catch (e) {
      if (e.code == 'unknown-file') throw NotOnServerException();
      // An older server does not know the request.
      if (e.status == 404) throw ApiException(200, 'protocol-mismatch');
      rethrow;
    }
  }

  /// Creates a link with which anybody can download the file or folder at [path] as it is now, until [expiresAt] or until
  /// it is withdrawn. The link contains the key to these files, and the server never sees that part of it.
  Future<Uri> createShare(String path, {DateTime? expiresAt}) async {
    final (:isFolder, :files) = await _syncedFiles(path);
    final share = await ShareKeys.generate();
    final chunkKeys = <String, String>{};
    for (final manifest in files.values) {
      for (final id in manifest.chunks) {
        chunkKeys[id] ??= await keys.exportChunkKey(id);
      }
    }
    final content = jsonEncode({
      'name': p.posix.basename(path),
      if (isFolder) 'folder': true,
      'expires': expiresAt?.millisecondsSinceEpoch,
      'files': [
        for (final MapEntry(key: file, value: manifest) in files.entries)
          {
            'path': isFolder ? file.substring(path.length + 1) : p.posix.basename(file),
            'size': manifest.size,
            'modified': manifest.modifiedMs,
            'chunks': [
              for (final id in manifest.chunks) [id, chunkKeys[id]],
            ],
          },
      ],
    });
    final info = {'secret': encodeBase64Url(share.secret), 'path': path, if (isFolder) 'folder': true};
    try {
      await _api.createShare(
        share.shareId,
        info: await keys.sealShareInfo(share.shareId, jsonEncode(info)),
        content: await share.sealContent(content),
        chunks: chunkKeys.keys.toList(),
        expiresAt: expiresAt,
      );
    } on ApiException catch (e) {
      // Another device changed the file, and its old content is already gone.
      if (e.code == 'missing-chunks') throw NotSyncedException(path);
      throw _withoutLinks(e);
    }
    return _shareLink(share.secret);
  }

  Uri _shareLink(Uint8List secret) => Uri.parse('${config.server}/share/#${encodeBase64Url(secret)}');

  /// An older server does not know the requests for links.
  static ApiException _withoutLinks(ApiException e) => e.status == 404 ? ApiException(200, 'protocol-mismatch') : e;

  /// The file at [path], or all files in the folder there, if the server has them just like this device.
  Future<({bool isFolder, Map<String, Manifest> files})> _syncedFiles(String path) async {
    final folder = LocalFolder(config.folder);
    if (!folder.exists) throw FolderMissingException();
    final state = SyncState(_store.statePath);
    try {
      final file = state.remote(path)?.manifest;
      final isFolder = FileSystemEntity.isDirectorySync(folder.absolute(path)) || file == null || file.deleted;
      final files = isFolder ? state.liveBelow('$path/') : {path: file};
      final bases = isFolder ? state.basesBelow('$path/') : {path: ?state.bases()[path]};
      final local = <String, FileInfo>{};
      if (!isFolder) {
        if (folder.stat(path) case final info?) local[path] = info;
      } else if (Directory(folder.absolute(path)).existsSync()) {
        final scan = await folder.scan(ignoreCase: false, below: path);
        if ([...scan.unreadable, ...scan.badNames].firstOrNull case final problem?) throw NotSyncedException(problem);
        local.addAll(scan.files);
      } else if (folder.stat(path) != null) {
        throw NotSyncedException(path);
      }
      for (final known in {...local.keys, ...bases.keys}) {
        final info = local[known], base = bases[known];
        if (info == null || base == null || !info.matches(base) || files[known]?.content != base.content) {
          throw NotSyncedException(known);
        }
      }
      await _checkNothingNew(state, path);
      if (files.isEmpty) throw NotOnServerException();
      return (isFolder: isFolder, files: files);
    } finally {
      state.close();
    }
  }

  /// Asks the server whether another device changed something at or below [path] since the last sync. Otherwise a link
  /// could lead to files that were deleted elsewhere.
  Future<void> _checkNothingNew(SyncState state, String path) async {
    for (var since = state.cursor, epoch = state.epoch, more = true; more;) {
      final page = await _api.changes(since, epoch: epoch);
      for (final change in page.changes) {
        final String changed;
        try {
          changed = (await keys.openManifest(change.fileId, change.rev, change.meta)).path;
        } on DecryptionException {
          // The sync reports it.
          continue;
        }
        if ((changed == path || changed.startsWith('$path/')) && state.remote(changed)?.rev != change.rev) {
          throw NotSyncedException(changed);
        }
      }
      (cursor: since, :epoch, :more) = (cursor: page.cursor, epoch: page.epoch, more: page.more);
    }
  }

  /// The links that still work, newest first.
  Future<List<SharedLink>> shares() async {
    final List<RemoteShare> shares;
    try {
      shares = await _api.shares();
    } on ApiException catch (e) {
      throw _withoutLinks(e);
    }
    return [
      for (final share in shares)
        await () async {
          Map<String, Object?> info;
          try {
            info = jsonDecode(await keys.openShareInfo(share.shareId, share.info)) as Map<String, Object?>;
          } on DecryptionException {
            // It can still be withdrawn.
            info = const {};
          }
          final secret = info['secret'] as String?;
          return (
            id: share.shareId,
            path: info['path'] as String?,
            isFolder: info['folder'] == true,
            link: secret == null ? null : _shareLink(decodeBase64Url(secret)),
            createdAt: share.createdAt,
            expiresAt: share.expiresAt,
          );
        }(),
    ];
  }

  /// Makes a link stop working at once. Files that somebody already downloaded stay with them.
  Future<void> removeShare(String id) async {
    try {
      await _api.deleteShare(id);
    } on ApiException catch (e) {
      // It expired, or another device was faster.
      if (e.status != 404) rethrow;
    }
  }

  /// Puts an older version back into the folder. The next sync sends it to the other devices.
  Future<void> restore(FileVersion version) async {
    final path = version.manifest.path;
    if (version.manifest.deleted) throw ArgumentError('A deletion cannot be restored.');
    if (!isValidPath(path, windows: Platform.isWindows)) throw FormatException('Unsafe path', path);
    final folder = LocalFolder(config.folder);
    if (!folder.exists) throw FolderMissingException();
    final before = folder.stat(path);
    final tmp = File(folder.absolute('$reservedPrefix-restore-${encodeBase64Url(randomBytes(9))}'));
    try {
      if (before != null) folder.copyMode(path, tmp..createSync());
      await fetchTo(tmp, version.manifest, _api, keys);
      folder.replace(path, tmp, before);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }
}
