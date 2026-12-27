import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:unorm_dart/unorm_dart.dart' as unorm;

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
      // What is behind a link is not synced, even if the server has a folder of the same name.
      final isOutside = dir.isNotEmpty && withParents(dir).any((part) => FileSystemEntity.isLinkSync(absolute(part)));
      final entities = !isOutside && folder.existsSync()
          ? folder.listSync(followLinks: false)
          : const <FileSystemEntity>[];
      for (final entity in entities) {
        final name = p.basename(entity.path);
        if (isIgnoredName(name) || entity is Link) continue;
        final path = '$prefix$name';
        if (entity is Directory) {
          entries[name] = (path: path, isFolder: true, size: 0, modified: null, state: EntryState.synced);
          continue;
        }
        if (_fileEntry(path, bases[path]) case final entry?) entries[name] = entry;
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
    return entries.values.toList()..sort(_compare);
  }

  FolderEntry? _fileEntry(String path, Base? base) {
    final info = _folder.stat(path);
    if (info == null) return null;
    return (
      path: path,
      isFolder: false,
      size: info.size,
      modified: DateTime.fromMicrosecondsSinceEpoch(info.modifiedUs),
      state: base != null && info.matches(base) ? EntryState.synced : EntryState.pending,
    );
  }

  static int _compare(FolderEntry a, FolderEntry b) {
    if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
    return a.path.toLowerCase().compareTo(b.path.toLowerCase());
  }

  /// Files and folders everywhere in the synced folder whose path has all words of [query], at least one of them in the
  /// name. Upper and lower case are the same. In the order of [list], without folders that cannot be read.
  Future<List<FolderEntry>> search(String query) async {
    final words = _searchable(query).split(RegExp(r'[\s/]+')).where((word) => word.isNotEmpty).toList();
    if (words.isEmpty) return const [];
    // Large folders take a while, and the user keeps typing.
    return Isolate.run(() => _search(words));
  }

  /// Some systems write `ü` as two characters, others as one.
  static String _searchable(String text) => unorm.nfc(text).toLowerCase();

  /// Reads the state once and looks closer only at what matches, unlike [list] for each folder.
  List<FolderEntry> _search(List<String> words) {
    bool matches(String path) {
      final whole = _searchable(path);
      final name = p.posix.basename(whole);
      return words.every(whole.contains) && words.any(name.contains);
    }

    final Map<String, Base> bases;
    final List<String> live;
    final state = SyncState(_statePath);
    try {
      bases = state.bases();
      live = state.livePathsBelow('');
    } finally {
      state.close();
    }

    final found = <FolderEntry>[];
    final here = <String>{};
    final folders = [''];
    while (folders.isNotEmpty) {
      final dir = folders.removeLast();
      final List<FileSystemEntity> entities;
      try {
        entities = Directory(absolute(dir)).listSync(followLinks: false);
      } on FileSystemException {
        continue;
      }
      for (final entity in entities) {
        final name = p.basename(entity.path);
        if (isIgnoredName(name) || entity is Link) continue;
        final path = dir.isEmpty ? name : '$dir/$name';
        here.add(path);
        if (entity is Directory) {
          folders.add(path);
          if (matches(path)) {
            found.add((path: path, isFolder: true, size: 0, modified: null, state: EntryState.synced));
          }
        } else if (matches(path)) {
          if (_fileEntry(path, bases[path]) case final entry?) found.add(entry);
        }
      }
    }
    for (final path in live) {
      // As in [list].
      if (bases.containsKey(path)) continue;
      // If a folder is known, those above it are as well.
      for (final part in withParents(path).takeWhile(here.add)) {
        if (!matches(part)) continue;
        found.add((path: part, isFolder: part != path, size: 0, modified: null, state: EntryState.remoteOnly));
      }
    }
    return found..sort(_compare);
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
