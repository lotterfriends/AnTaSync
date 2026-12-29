import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'api.dart';
import 'code_pairing.dart';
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

/// It is in a shared folder, or contains one. Those have keys of their own, for which there are no links yet.
class LinkToSharedException implements Exception {}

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

  /// Shows a short code instead, with which the other device asks for the same. Throws a [PairingException] if the server is
  /// too old for that.
  Future<PairingOffer> offerPairing() =>
      PairingOffer.start(Api(config.server, config.token), () async => (await createPairingCode()).code);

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
  List<Manifest> knownFiles() => _filesIn(_store);

  /// The same as [knownFiles], without making the user interface wait.
  Future<List<Manifest>> loadKnownFiles() => _loadFrom(_store);

  /// Static, so that only the store goes to the other isolate.
  static Future<List<Manifest>> _loadFrom(ConfigStore store) => Isolate.run(() => _filesIn(store));

  static List<Manifest> _filesIn(ConfigStore store) {
    final shared = {for (final f in store.loadFolders().values) f.path: store.folderStatePath(f.id)};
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
    add(store.statePath, (file) => withParents(file.path).any(shared.containsKey) ? null : file);
    for (final MapEntry(key: path, value: statePath) in shared.entries) {
      add(statePath, (file) => file.withPath('$path/${file.path}'));
    }
    return files..sort((a, b) => a.path.compareTo(b.path));
  }

  /// What is known about one file, or null. The path in the result is the one in its shared folder, if it is in one.
  Manifest? knownFile(String path) {
    final shared = _store.loadFolders().values.where((folder) => path.startsWith('${folder.path}/')).firstOrNull;
    final state = SyncState(shared == null ? _store.statePath : _store.folderStatePath(shared.id));
    try {
      return state.remote(shared == null ? path : path.substring(shared.path.length + 1))?.manifest;
    } finally {
      state.close();
    }
  }

  Future<StorageUsage> usage() => _api.usage();

  /// Makes room on the server: older versions and deleted files cannot be restored afterwards.
  Future<void> deleteOldVersions() => _api.deleteOldVersions();

  /// The versions the server still holds.
  Future<FileHistory> history(String path) => _at(path, (at) async {
    final fileId = await at.keys.fileId(at.path);
    final versions = <FileVersion>[];
    final answer = await at.api.history(fileId);
    var page = answer.versions;
    while (true) {
      for (final v in page) {
        try {
          final manifest = await at.keys.openManifest(fileId, v.rev, v.meta);
          versions.add((rev: v.rev, manifest: manifest, createdAt: v.createdAt, path: path));
        } on DecryptionException {
          // The others can still be restored.
        }
      }
      // Someone with a stolen API key can add any number of damaged versions. The good ones are behind them.
      if (page.isEmpty || versions.length >= 100) break;
      final last = page.last.rev;
      page = (await at.api.history(fileId, before: last)).versions;
      // An older server sends the same page again.
      if (page.isNotEmpty && page.first.rev >= last) break;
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
    if (!files.canLink(path)) throw LinkToSharedException();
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
