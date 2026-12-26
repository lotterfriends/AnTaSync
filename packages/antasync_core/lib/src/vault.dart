import 'dart:io';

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

/// The server does not have this file (any more).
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

  /// The versions the server still holds, newest first.
  Future<List<FileVersion>> history(String path) async {
    final fileId = await keys.fileId(path);
    final versions = <FileVersion>[];
    for (final v in await _api.history(fileId)) {
      try {
        versions.add((rev: v.rev, manifest: await keys.openManifest(fileId, v.rev, v.meta), createdAt: v.createdAt));
      } on DecryptionException {
        // The others can still be restored.
      }
    }
    return versions;
  }

  /// Decides, for all devices, whether the server keeps older versions of a file. If not, it deletes those it has. Only
  /// the last content before a deletion is still kept for a while.
  Future<void> setVersioned(String path, bool versioned) async {
    final fileId = await keys.fileId(path);
    for (var attempt = 1; ; attempt++) {
      try {
        final current = await _api.file(fileId);
        final manifest = await keys.openManifest(fileId, current.rev, current.meta);
        if (manifest.deleted) throw NotOnServerException();
        final changed = manifest.withVersioned(versioned, device: config.deviceName);
        final understood = await _api.commit(
          fileId,
          baseRev: current.rev,
          meta: await keys.sealMeta(fileId, current.rev + 1, changed.toJson()),
          chunks: changed.chunks,
          versioned: versioned,
        );
        if (!understood) throw ApiException(200, 'protocol-mismatch');
        return;
      } on ApiException catch (e) {
        if (e.status == 404) throw NotOnServerException();
        // The file was changed in between, which is likely for those this is meant for.
        if (e.code != 'conflict' || attempt == 10) rethrow;
      }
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
