import 'dart:io';

import 'package:path/path.dart' as p;

import 'api.dart';
import 'config.dart';
import 'crypto.dart';
import 'engine.dart';
import 'file_manager.dart';
import 'files.dart';
import 'folder_keys.dart';
import 'folder_sharing.dart';
import 'manifest.dart';
import 'pairing.dart';
import 'shared_folders.dart';
import 'state.dart';
import 'vault_engine.dart';

typedef VaultDevice = ({String id, String name, DateTime createdAt, DateTime lastSeen, bool isThis});

/// [path] is where the file is in the synced folder. The manifest of a file in a shared folder only knows the path from there.
typedef FileVersion = ({int rev, Manifest manifest, DateTime createdAt, String path});

/// The versions of a file, newest first. [versioned] tells whether older ones are kept, or is null if the server is too old
/// for a choice.
typedef FileHistory = ({List<FileVersion> versions, bool? versioned});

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

  VaultEngine engine({void Function(SyncProgress)? onProgress}) =>
      VaultEngine(config: config, keys: keys, store: _store, onProgress: onProgress);

  late final FolderSharing sharing = FolderSharing(config, keys, _store, _api);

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

  /// Leaves a shared folder, or ends the sharing if it belongs to this vault. Its files stay on all devices. No other sync
  /// may be running. Throws a [SharingException] if this device does not have all of the files, because they could not be
  /// fetched afterwards. With [force], it does not look.
  Future<void> leaveFolder(String folderId, {bool force = false}) async {
    if (!force && !(await sharing.list()).any((folder) => folder.id == folderId && folder.code != null)) {
      final syncing = engine();
      try {
        await syncing.sync();
        if (!syncing.isComplete(folderId)) throw SharingException(SharingProblem.incomplete);
      } finally {
        syncing.close();
      }
    }
    await sharing.leave(folderId);
  }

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
    for (final path in [_store.statePath, ..._store.loadFolders().keys.map(_store.folderStatePath)]) {
      final state = SyncState(path);
      try {
        state.reset();
      } finally {
        state.close();
      }
    }
  }

  FileManager get files => FileManager(config.folder, _store.statePath, [
    for (final folder in _store.loadFolders().values) (path: folder.path, statePath: _store.folderStatePath(folder.id)),
  ]);

  /// Does [work] with what a file belongs to: the vault, or the shared folder it is in. `path` is the one from there.
  Future<T> _at<T>(
    String path,
    Future<T> Function(({Api api, VaultKeys keys, LocalFolder folder, String path})) work,
  ) async {
    for (final shared in _store.loadFolders().values) {
      if (!path.startsWith('${shared.path}/')) continue;
      final place = await FolderPlace.open(keys, shared.id, shared.sealed);
      final api = Api(config.server, config.token, shared.id);
      try {
        return await work((
          api: api,
          keys: await VaultKeys.derive(place.key!),
          folder: LocalFolder(LocalFolder(config.folder).absolute(shared.path)),
          path: path.substring(shared.path.length + 1),
        ));
      } finally {
        api.close();
      }
    }
    return work((api: _api, keys: keys, folder: LocalFolder(config.folder), path: path));
  }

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
      // They are put into the new folder as if this device had just joined. What is there under the same name is private.
      _store.saveFolders({});
    }
    final changed = config.withFolder(to);
    _store.save(changed);
    close();
    return Vault._(changed, keys, _store);
  }

  static bool isEmptyFolder(String path) => !Directory(path).existsSync() || Directory(path).listSync().isEmpty;

  /// All files known to the vault, deleted ones included.
  List<Manifest> knownFiles() {
    final shared = {for (final f in _store.loadFolders().values) f.path: _store.folderStatePath(f.id)};
    final files = <Manifest>[];
    void add(String statePath, Manifest? Function(Manifest) convert) {
      final state = SyncState(statePath);
      try {
        files.addAll(state.remotes().values.map((remote) => convert(remote.manifest)).nonNulls);
      } finally {
        state.close();
      }
    }

    // Files from before a folder was shared are in both.
    add(_store.statePath, (file) => withParents(file.path).any(shared.containsKey) ? null : file);
    for (final MapEntry(key: path, value: statePath) in shared.entries) {
      add(statePath, (file) => file.withPath('$path/${file.path}'));
    }
    return files..sort((a, b) => a.path.compareTo(b.path));
  }

  Future<StorageUsage> usage() => _api.usage();

  /// Makes room on the server: older versions and deleted files cannot be restored afterwards.
  Future<void> deleteOldVersions() => _api.deleteOldVersions();

  /// The versions the server still holds.
  Future<FileHistory> history(String path) => _at(path, (at) async {
    final fileId = await at.keys.fileId(at.path);
    final versions = <FileVersion>[];
    final answer = await at.api.history(fileId);
    for (final v in answer.versions) {
      try {
        final manifest = await at.keys.openManifest(fileId, v.rev, v.meta);
        versions.add((rev: v.rev, manifest: manifest, createdAt: v.createdAt, path: path));
      } on DecryptionException {
        // The others can still be restored.
      }
    }
    return (versions: versions, versioned: answer.versioned);
  });

  /// Decides, for all devices, whether the server keeps older versions of a file. If not, it deletes those it has. Only
  /// the last content before a deletion is still kept for a while.
  Future<void> setVersioned(String path, bool versioned) async {
    try {
      await _at(path, (at) async => at.api.setVersioned(await at.keys.fileId(at.path), versioned));
    } on ApiException catch (e) {
      if (e.code == 'unknown-file') throw NotOnServerException();
      // An older server does not know the request.
      if (e.status == 404) throw ApiException(200, 'protocol-mismatch');
      rethrow;
    }
  }

  /// Puts an older version back into the folder. The next sync sends it to the other devices.
  Future<void> restore(FileVersion version) => _at(version.path, (at) async {
    final path = at.path;
    if (version.manifest.deleted) throw ArgumentError('A deletion cannot be restored.');
    if (!isValidPath(path, windows: Platform.isWindows)) throw FormatException('Unsafe path', path);
    final folder = at.folder;
    if (!folder.exists) throw FolderMissingException();
    final before = folder.stat(path);
    final tmp = File(folder.absolute('$reservedPrefix-restore-${encodeBase64Url(randomBytes(9))}'));
    try {
      if (before != null) folder.copyMode(path, tmp..createSync());
      await fetchTo(tmp, version.manifest, at.api, at.keys);
      folder.replace(path, tmp, before);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  });
}
