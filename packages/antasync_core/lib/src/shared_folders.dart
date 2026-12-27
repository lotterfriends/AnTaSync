import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'api.dart';
import 'config.dart';
import 'crypto.dart';
import 'engine.dart';
import 'files.dart';
import 'folder_keys.dart';
import 'manifest.dart';
import 'state.dart';

/// A shared folder on this device. [sealed] is a [FolderPlace] for the devices of the vault.
typedef MountedFolder = ({String id, String memberId, String path, String sealed, bool owner});

/// Remembers where the shared folders are on this device.
extension MountedFolders on ConfigStore {
  Map<String, MountedFolder> loadFolders() {
    if (!foldersFile.existsSync()) return {};
    final json = jsonDecode(foldersFile.readAsStringSync()) as Map<String, Object?>;
    return {
      for (final MapEntry(key: id, :value as Map<String, Object?>) in json.entries)
        id: (
          id: id,
          memberId: value['memberId'] as String,
          path: value['path'] as String,
          sealed: value['sealed'] as String,
          owner: value['owner'] as bool,
        ),
    };
  }

  void saveFolders(Map<String, MountedFolder> folders) => ConfigStore.write(foldersFile, {
    for (final MapEntry(key: id, value: folder) in folders.entries)
      id: {'memberId': folder.memberId, 'path': folder.path, 'sealed': folder.sealed, 'owner': folder.owner},
  });
}

/// The shared folder with this [id] was put at [path] on this device.
void markFolder(LocalFolder root, String path, String id) =>
    File(p.join(root.absolute(path), folderMarker)).writeAsStringSync('$id\n');

/// The shared folders after a look at the server. [tag] stands for the state of the server, or is null if it is too old.
typedef FoundFolders = ({
  Map<String, MountedFolder> folders,
  Map<String, VaultKeys> keys,

  /// Those whose files may still be in the vault, from before they were shared.
  Set<String> converted,
  List<SyncIssue> issues,
  List<String> requests,
  String? tag,
});

/// Puts the shared folders of a vault where they belong on this device. Every other device does the same, so whatever is
/// decided here goes to the server first.
class FolderPlacer {
  /// [closeState] is called before the sync state of a folder is deleted, or the folder is moved.
  FolderPlacer(this._store, this._keys, this._api, String root, {required this._closeState})
    : _root = LocalFolder(root);

  final ConfigStore _store;
  final VaultKeys _keys;
  final Api _api;
  final LocalFolder _root;
  final void Function(String folderId) _closeState;
  late Map<String, MountedFolder> _here;
  late SyncState _state;

  /// [state] is that of the vault, which nobody else may be syncing.
  Future<FoundFolders> update(SyncState state) async {
    _state = state;
    _here = _store.loadFolders();
    final keys = <String, VaultKeys>{};
    final converted = <String>{};
    final issues = <SyncIssue>[];
    final requests = <String>[];
    final found = await _api.folders();
    if (found == null) {
      // Without them, their files would look like normal ones.
      if (_here.isNotEmpty) throw ApiException(200, 'protocol-mismatch');
      return (folders: _here, keys: keys, converted: converted, issues: issues, requests: requests, tag: null);
    }

    for (final id in _here.keys.toSet().difference({
      for (final f in found.folders)
        if (f.active) f.folderId,
    })) {
      _release(_here[id]!);
    }
    for (final remote in found.folders) {
      if (!remote.active) continue;
      final id = remote.folderId;
      try {
        final (folder, place) = await _open(remote) ?? (null, null);
        if (folder == null || place == null) continue;
        final folderKeys = await VaultKeys.derive(place.key!);
        if (folderKeys.vaultId != id) throw DecryptionException('folder');
        if (place.path.split('/').any(isIgnoredName) || !isValidPath(place.path, windows: Platform.isWindows)) {
          issues.add((kind: IssueKind.badName, path: place.path, detail: ''));
          continue;
        }
        if (await _settle(folder, place)) {
          keys[id] = folderKeys;
          if (place.converted && _here[id]!.path == place.path) converted.add(id);
        } else if (_here[id] case final gone?) {
          issues.add((kind: IssueKind.sharedFolderGone, path: gone.path, detail: ''));
        }
        if (remote.waiting > 0) requests.add(_here[id]?.path ?? place.path);
      } on DecryptionException {
        issues.add((
          kind: IssueKind.damaged,
          path: _here[id]?.path ?? 'Shared folder ${id.substring(0, 8)}',
          detail: '',
        ));
      } on FileSystemException catch (e) {
        final path = _here[id]?.path ?? 'Shared folder ${id.substring(0, 8)}';
        issues.add((kind: IssueKind.fileError, path: path, detail: e.osError?.message ?? e.message));
      }
    }
    return (folders: {..._here}, keys: keys, converted: converted, issues: issues, requests: requests, tag: found.tag);
  }

  /// Null if there is nothing to do yet.
  Future<(RemoteFolder, FolderPlace)?> _open(RemoteFolder remote) async {
    final place = await FolderPlace.open(_keys, remote.folderId, remote.sealed);
    if (place.key != null) return (remote, place);
    if (remote.grant.isEmpty) return null;
    // The owner has just let this vault in.
    final granted = await FolderGrant.openKey(remote.folderId, place.privateKey, place.publicKey, remote.grant);
    final opened = FolderPlace(me: place.me, key: granted.key);
    final next = await _place(remote, opened, _freePath(granted.safeName, remote.folderId));
    return next == null ? null : (next, await FolderPlace.open(_keys, remote.folderId, next.sealed));
  }

  /// Tells all devices of this vault that the folder is at [path]. Null if one of them was faster.
  Future<RemoteFolder?> _place(RemoteFolder remote, FolderPlace place, String path) async {
    final keys = await VaultKeys.derive(place.key!);
    final sealed = await _keys.sealFolder(remote.folderId, place.at(path).toJson());
    final name = await keys.sealMemberName(remote.memberId, place.me);
    try {
      await _api.updateFolder(remote.folderId, before: remote.sealed, sealed: sealed, encName: name);
    } on ApiException catch (e) {
      if (e.status == 409 || e.status == 403) return null;
      rethrow;
    }
    return (
      folderId: remote.folderId,
      memberId: remote.memberId,
      owner: remote.owner,
      active: true,
      sealed: sealed,
      grant: '',
      waiting: remote.waiting,
    );
  }

  /// Makes sure that the folder is here, and at the same place as on the other devices. False if it cannot be synced now.
  Future<bool> _settle(RemoteFolder remote, FolderPlace place) async {
    final id = remote.folderId;
    final known = _here[id];
    var folder = remote;
    var target = place.path;

    if (known == null) {
      // Files that happen to be there are not meant for others, unless it is the folder that was shared.
      if (!place.converted && _isTaken(target, id)) {
        final free = _freePath(target, id);
        final moved = await _place(remote, place, free);
        if (moved == null) return false;
        (folder, target) = (moved, free);
      }
      if (place.converted) _makeWay(target, id);
      _closeState(id);
      _store.deleteFolderState(id);
      Directory(_root.absolute(target)).createSync(recursive: true);
      markFolder(_root, target, id);
      _remember(folder, target);
      return true;
    }

    final here = _locate(known);
    if (here == null) {
      _remember(folder, known.path);
      return false;
    }
    if (here != known.path) {
      // Renamed or moved on this device. If another one did that as well, it was first.
      if (target == known.path) {
        final moved = await _place(remote, place, here);
        if (moved != null) (folder, target) = (moved, here);
      }
      _remember(folder, here);
    }
    if (target == here) {
      // Another device had a folder of its own with the same name.
      if (!place.converted && _state.livePathsBelow('$here/').isNotEmpty) {
        final free = _freePath(here, id);
        final moved = await _place(folder, place, free);
        if (moved == null) return true;
        (folder, target) = (moved, free);
      }
    } else if (_isTaken(target, id, from: here)) {
      final free = _freePath(target, id, from: here);
      final moved = await _place(folder, place, free);
      if (moved == null) return true;
      (folder, target) = (moved, free);
    }
    if (target != here && !_move(id, here, target)) return true;
    _remember(folder, target);
    return true;
  }

  void _remember(RemoteFolder folder, String path) {
    final next = (
      id: folder.folderId,
      memberId: folder.memberId,
      path: path,
      sealed: folder.sealed,
      owner: folder.owner,
    );
    if (_here[folder.folderId] == next) return;
    _here[folder.folderId] = next;
    _store.saveFolders(_here);
  }

  /// This device has never synced a folder that was shared with the files in it, but may have a private one with the same
  /// name. That one gets another name, because its files are not meant for the others.
  void _makeWay(String path, String id) {
    final folder = Directory(_root.absolute(path));
    if (!folder.existsSync() || _marker(path) == id || _state.basesBelow('$path/').isNotEmpty) return;
    if (folder.listSync().isNotEmpty) folder.renameSync(_root.absolute(_freePath(path, id)));
  }

  static String _movingName(String id) => '$reservedPrefix-moving-$id';

  /// Deletes a folder that has nothing but empty folders in it.
  static void _deleteEmpty(Directory folder) {
    if (!folder.existsSync()) return;
    folder.listSync(followLinks: false).whereType<Directory>().forEach(_deleteEmpty);
    folder.deleteSync();
  }

  /// False if it is being synced right now.
  bool _move(String id, String from, String to) {
    _closeState(id);
    final state = SyncState(_store.folderStatePath(id));
    try {
      final lease = state.acquireLease();
      if (lease == null) return false;
      try {
        // By way of another name, because one place may be inside the other, or differ only in case.
        final moving = Directory(_root.absolute(from)).renameSync(_root.absolute(_movingName(id)));
        try {
          final target = Directory(_root.absolute(to));
          _deleteEmpty(target);
          target.parent.createSync(recursive: true);
          moving.renameSync(target.path);
        } on FileSystemException {
          Directory(_root.absolute(from)).parent.createSync(recursive: true);
          moving.renameSync(_root.absolute(from));
          rethrow;
        }
      } finally {
        lease.release();
      }
    } finally {
      state.close();
    }
    return true;
  }

  /// The folder is not shared any more, or not with this vault. Its files stay, and are normal ones from now on.
  void _release(MountedFolder folder) {
    if (_marker(folder.path) == folder.id) File(p.join(_root.absolute(folder.path), folderMarker)).deleteSync();
    _closeState(folder.id);
    _store.deleteFolderState(folder.id);
    _here.remove(folder.id);
    _store.saveFolders(_here);
  }

  String? _marker(String path) {
    final file = File(p.join(_root.absolute(path), folderMarker));
    return file.existsSync() ? file.readAsStringSync().trim() : null;
  }

  /// Where the folder is now, or null if it is gone.
  String? _locate(MountedFolder folder) {
    final moving = Directory(_root.absolute(_movingName(folder.id)));
    if (moving.existsSync() && !_isFolder(folder.path)) {
      // The app was ended while it moved the folder.
      Directory(_root.absolute(folder.path)).parent.createSync(recursive: true);
      moving.renameSync(_root.absolute(folder.path));
    }
    if (_isFolder(folder.path)) {
      if (_marker(folder.path) == folder.id) return folder.path;
      if (_looksLike(folder)) {
        markFolder(_root, folder.path, folder.id);
        return folder.path;
      }
    }
    return _search('', folder.id);
  }

  bool _isFolder(String path) =>
      FileSystemEntity.typeSync(_root.absolute(path), followLinks: false) == FileSystemEntityType.directory;

  /// Whether files of the shared folder are there. Someone may only have deleted the marker.
  bool _looksLike(MountedFolder folder) {
    final state = SyncState(_store.folderStatePath(folder.id));
    try {
      return state.bases().entries.any((e) => _root.stat('${folder.path}/${e.key}')?.matches(e.value) ?? false);
    } finally {
      state.close();
    }
  }

  String? _search(String dir, String id) {
    final List<FileSystemEntity> entries;
    try {
      entries = Directory(dir.isEmpty ? _root.root : _root.absolute(dir)).listSync(followLinks: false);
    } on FileSystemException {
      return null;
    }
    final others = {
      for (final folder in _here.values)
        if (folder.id != id) folder.path,
    };
    for (final entry in entries.whereType<Directory>()) {
      final name = p.basename(entry.path);
      final path = dir.isEmpty ? name : '$dir/$name';
      if (isIgnoredName(name) || others.contains(path)) continue;
      if (_marker(path) == id) return path;
      if (_search(path, id) case final found?) return found;
    }
    return null;
  }

  /// Whether something else has the place, on this device or in the vault. [from] is where the folder is now.
  bool _isTaken(String path, String id, {String? from}) {
    if (_isBlocked(p.posix.dirname(path), id) || _state.isLive(path)) return true;
    for (final other in _here.values) {
      if (other.id != id && _contains(path, other.path)) return true;
    }
    if (_state.livePathsBelow('$path/').isNotEmpty) return true;
    // That goes along with the folder.
    if (from != null && from != path && _contains(from, path)) return false;
    final full = _root.absolute(path);
    return switch (FileSystemEntity.typeSync(full, followLinks: false)) {
      FileSystemEntityType.notFound => false,
      FileSystemEntityType.directory => _marker(path) != id && _hasFiles(path, from),
      _ => true,
    };
  }

  /// Whether no shared folder can be put into [dir], which may be `.`.
  bool _isBlocked(String dir, String id) => withParents(dir).any(
    (part) =>
        _state.isLive(part) ||
        _here.values.any((other) => other.id != id && other.path == part) ||
        !const {
          FileSystemEntityType.notFound,
          FileSystemEntityType.directory,
        }.contains(FileSystemEntity.typeSync(_root.absolute(part), followLinks: false)),
  );

  /// Whether there is anything in [dir] but empty folders and the folder at [except].
  bool _hasFiles(String dir, String? except) =>
      Directory(_root.absolute(dir)).listSync(followLinks: false).any((entry) {
        final path = '$dir/${p.basename(entry.path)}';
        if (path == except) return false;
        return entry is! Directory || _hasFiles(path, except);
      });

  static bool _contains(String folder, String path) => withParents(path).contains(folder);

  String _freePath(String path, String id, {String? from}) {
    // Next to it, all other names would be taken as well.
    final base = _isBlocked(p.posix.dirname(path), id) ? p.posix.basename(path) : path;
    if (!_isTaken(base, id, from: from)) return base;
    for (var i = 2; ; i++) {
      final candidate = '$base ($i)';
      if (!_isTaken(candidate, id, from: from)) return candidate;
    }
  }
}
