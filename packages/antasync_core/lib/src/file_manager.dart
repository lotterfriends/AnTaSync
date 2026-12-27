import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'crypto.dart';
import 'files.dart';
import 'manifest.dart';
import 'state.dart';

enum EntryState {
  /// As on the server.
  synced,

  /// Here, but not (in this form) on the server yet.
  pending,

  /// On the server, but not here yet.
  remoteOnly,
}

typedef FolderEntry = ({String path, bool isFolder, int size, DateTime? modified, EntryState state});

/// A file operation that is refused, with the reason.
class FileOperationException implements Exception {
  FileOperationException(this.reason);
  final FileOperationError reason;
  @override
  String toString() => 'FileOperationException: ${reason.name}';
}

enum FileOperationError {
  invalidName,
  exists,
  intoItself,

  /// The folder to sync contains the settings of AnTaSync, or the other way round.
  containsSettings,
}

/// Shows and changes the synced folder for a user interface. Changes are plain changes to local
/// files: the sync picks them up like those of any other program.
class FileManager {
  FileManager(String root, this._statePath) : _folder = LocalFolder(root);

  final LocalFolder _folder;
  final String _statePath;

  String absolute(String path) => path.isEmpty ? _folder.root : _folder.absolute(path);

  /// What is in the folder [dir], and what is about to arrive there. Folders first, then by name.
  List<FolderEntry> list(String dir) {
    final prefix = dir.isEmpty ? '' : '$dir/';
    final entries = <String, FolderEntry>{};
    final state = SyncState(_statePath);
    try {
      final bases = state.basesBelow(prefix);
      final folder = Directory(absolute(dir));
      final entities = folder.existsSync() ? folder.listSync(followLinks: false) : const <FileSystemEntity>[];
      for (final entity in entities) {
        final name = p.basename(entity.path);
        if (isIgnoredName(name) || entity is Link) continue;
        final path = '$prefix$name';
        if (entity is Directory) {
          entries[name] = (path: path, isFolder: true, size: 0, modified: null, state: EntryState.synced);
          continue;
        }
        final info = _folder.stat(path);
        if (info == null) continue;
        final base = bases[path];
        entries[name] = (
          path: path,
          isFolder: false,
          size: info.size,
          modified: DateTime.fromMicrosecondsSinceEpoch(info.modifiedUs),
          state: base != null && info.matches(base) ? EntryState.synced : EntryState.pending,
        );
      }
      for (final path in state.livePathsBelow(prefix)) {
        final parts = path.substring(prefix.length).split('/');
        // A file with a base was here before: it was deleted, not waiting to arrive.
        if (bases.containsKey(path)) continue;
        entries.putIfAbsent(
          parts.first,
          () => (
            path: '$prefix${parts.first}',
            isFolder: parts.length > 1,
            size: 0,
            modified: null,
            state: EntryState.remoteOnly,
          ),
        );
      }
    } finally {
      state.close();
    }
    return entries.values.toList()..sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      return a.path.toLowerCase().compareTo(b.path.toLowerCase());
    });
  }

  /// Size and times of a file, or null if it is not there.
  FileInfo? stat(String path) => _folder.stat(path);

  /// Puts [content] at [path], if the file there is still as [expected], or gone. Otherwise someone else has changed it, and
  /// [content] goes into a copy next to it, named after [device]. Returns where it is now.
  String write(String path, Uint8List content, {required FileInfo expected, required String device}) {
    // Not next to the file, as that folder may be gone.
    final tmp = File(absolute('$reservedPrefix-write-${encodeBase64Url(randomBytes(9))}'))..createSync();
    try {
      // The file may be one that others must not read.
      setMode(tmp.path, 6 << 6);
      tmp.writeAsBytesSync(content, flush: true);
      final isGone = _folder.stat(path) == null;
      if (!isGone) _folder.copyMode(path, tmp);
      try {
        _folder.replace(path, tmp, isGone ? null : expected);
        return path;
      } on FileChangedException {
        final copy = _folder.conflictPath(path, device);
        _folder.replace(copy, tmp, null);
        return copy;
      }
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }

  void createFolder(String dir, String name) {
    final path = _child(dir, name);
    _requireFree(path);
    Directory(absolute(path)).createSync();
  }

  /// Copies a file from outside into [dir]. An existing file is kept, the new one gets a number.
  Future<String> import(String source, String dir) async {
    final name = p.basename(source);
    var path = _child(dir, name);
    // Under a reserved name first, so that no half-copied file is synced.
    final tmp = File(absolute(dir.isEmpty ? _tempName() : '$dir/${_tempName()}'));
    try {
      await File(source).copy(tmp.path);
      for (var i = 2; !_isFree(path); i++) {
        path = _child(dir, '${p.basenameWithoutExtension(name)} ($i)${p.extension(name)}');
      }
      tmp.renameSync(absolute(path));
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
    return path;
  }

  /// Renames a file or folder, or moves it to [dir].
  void move(String path, String dir, String name) {
    final target = _child(dir, name);
    if (target == path) return;
    if (target.startsWith('$path/')) throw FileOperationException(FileOperationError.intoItself);
    _requireFree(target);
    final full = absolute(path);
    FileSystemEntity.isDirectorySync(full)
        ? Directory(full).renameSync(absolute(target))
        : File(full).renameSync(absolute(target));
  }

  void delete(String path) {
    final full = absolute(path);
    FileSystemEntity.isDirectorySync(full) ? Directory(full).deleteSync(recursive: true) : File(full).deleteSync();
  }

  String _tempName() => '$reservedPrefix-import-${encodeBase64Url(randomBytes(9))}';

  String _child(String dir, String name) {
    if (name.contains('/') || isIgnoredName(name) || !isValidPath(name, windows: Platform.isWindows)) {
      throw FileOperationException(FileOperationError.invalidName);
    }
    return dir.isEmpty ? name : '$dir/$name';
  }

  bool _isFree(String path) =>
      FileSystemEntity.typeSync(absolute(path), followLinks: false) == FileSystemEntityType.notFound;

  void _requireFree(String path) {
    if (!_isFree(path)) throw FileOperationException(FileOperationError.exists);
  }
}
