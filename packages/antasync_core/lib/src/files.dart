import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'crypto.dart';
import 'manifest.dart';
import 'state.dart';

/// Size and times of a local file. Equal stats are taken to mean equal content.
typedef FileInfo = ({int size, int modifiedUs, int changedUs});

extension FileInfoMatch on FileInfo {
  bool matches(Base base) => size == base.size && modifiedUs == base.modifiedUs && changedUs == base.changedUs;
}

/// The file is not as it was a moment ago. The next pass will look at it again.
class FileChangedException implements Exception {}

class ScanResult {
  ScanResult({required this.ignoreCase});

  /// Whether `a` and `A` are the same file here.
  final bool ignoreCase;

  final files = <String, FileInfo>{};

  /// Folders and files that could not be read. They must not be mistaken for deleted ones.
  final unreadable = <String>[];

  /// The folders, with their paths by [key].
  final folders = <String, String>{};

  /// Symbolic links, with their paths by [key]. Neither they nor what is behind them is synced.
  final links = <String, String>{};

  /// Files whose names cannot be handled.
  final badNames = <String>[];

  bool isUnreadable(String path) =>
      unreadable.any((entry) => entry.isEmpty || path == entry || path.startsWith('$entry/'));

  /// The same for all spellings that mean the same file here.
  String key(String path) => ignoreCase ? path.toLowerCase() : path;

  /// The link at or above [path], or null.
  String? linkAt(String path) {
    if (links.isEmpty) return null;
    for (final part in withParents(path)) {
      if (links[key(part)] case final link?) return link;
    }
    return null;
  }
}

/// [path] and the folders above it, from the inside out.
Iterable<String> withParents(String path) sync* {
  for (var part = path; part != '.'; part = p.posix.dirname(part)) {
    yield part;
  }
}

/// The synced folder. All paths are relative, with `/` between the parts.
class LocalFolder {
  LocalFolder(this.root);

  final String root;

  bool _tmpIsPrivate = false;

  Directory get _tmp => Directory(p.join(root, '$reservedPrefix-tmp'));

  String absolute(String path) => p.joinAll([root, ...path.split('/')]);

  bool get exists => FileSystemEntity.isDirectorySync(root);

  /// The regular file at [path], or null. Links are not followed.
  FileInfo? stat(String path) {
    final full = absolute(path);
    if (FileSystemEntity.typeSync(full, followLinks: false) != FileSystemEntityType.file) return null;
    final stat = FileStat.statSync(full);
    if (stat.type != FileSystemEntityType.file) return null;
    return (
      size: stat.size,
      modifiedUs: stat.modified.microsecondsSinceEpoch,
      changedUs: stat.changed.microsecondsSinceEpoch,
    );
  }

  bool isLink(String path) => FileSystemEntity.isLinkSync(absolute(path));

  /// Whether there may be something at [path] that cannot be looked at, for lack of permission or because the drive
  /// fails. Otherwise a file without [stat] is really gone.
  bool isInaccessible(String path) {
    final full = absolute(path);
    if (FileSystemEntity.typeSync(full, followLinks: false) != FileSystemEntityType.notFound) return false;
    try {
      File(full).lengthSync();
      return false;
    } on PathNotFoundException {
      return false;
    } on FileSystemException catch (e) {
      // A file has taken the place of the folder above. Windows reports that as a missing path.
      return Platform.isWindows || e.osError?.errorCode != _notADirectory;
    }
  }

  /// The limit of nearly all file systems.
  static const _maxNameBytes = 255;
  static const _notADirectory = 20;
  static const _ownerOnly = 7 << 6;
  static const _allModes = 0xfff;

  /// Everything in the synced folder, or only what is in the folder [below]. Leaves out the folders in [except], which are
  /// given by [ScanResult.key].
  Future<ScanResult> scan({required bool ignoreCase, String below = '', Set<String> except = const {}}) async {
    final result = ScanResult(ignoreCase: ignoreCase);
    await _scan(below, result, except);
    return result;
  }

  Future<void> _scan(String dir, ScanResult result, Set<String> except) async {
    final List<FileSystemEntity> entries;
    try {
      entries = await Directory(dir.isEmpty ? root : absolute(dir)).list(followLinks: false).toList();
    } on FileSystemException {
      result.unreadable.add(dir);
      return;
    }
    for (final entry in entries) {
      final name = p.basename(entry.path);
      if (isIgnoredName(name)) continue;
      final path = dir.isEmpty ? name : '$dir/$name';
      if (except.contains(result.key(path))) continue;
      if (entry is Link) {
        result.links[result.key(path)] = path;
        continue;
      }
      if (!isValidPath(path, windows: Platform.isWindows)) {
        result.badNames.add(path);
      } else if (entry is Directory) {
        result.folders[result.key(path)] = path;
        await _scan(path, result, except);
      } else {
        final info = stat(path);
        if (info != null) {
          result.files[path] = info;
        } else if (isInaccessible(path)) {
          result.unreadable.add(path);
        }
      }
    }
  }

  /// Whether `a` and `A` are the same file here, as on Android's shared storage.
  bool detectCaseInsensitive() {
    _tmp.createSync();
    final probe = File(p.join(_tmp.path, 'CaseProbe'))..writeAsStringSync('');
    try {
      return File(p.join(_tmp.path, 'caseprobe')).existsSync();
    } finally {
      probe.deleteSync();
      try {
        // Not recursive: partial downloads of an earlier sync must stay.
        _tmp.deleteSync();
      } on FileSystemException {
        // Still in use.
      }
    }
  }

  void clearTemp() {
    if (_tmp.existsSync()) _tmp.deleteSync(recursive: true);
  }

  File tempFile(String name) {
    _tmp.createSync();
    if (!_tmpIsPrivate) {
      // The file may replace one that others must not read.
      setMode(_tmp.path, _ownerOnly);
      _tmpIsPrivate = true;
    }
    return File(p.join(_tmp.path, name));
  }

  /// Creates the folders above [path], and refuses to go through links out of the synced folder.
  void _prepareParent(String path) {
    if (!isValidPath(path, windows: Platform.isWindows)) throw FileSystemException('Unsafe path', path);
    var dir = root;
    final parts = path.split('/');
    for (final part in parts.take(parts.length - 1)) {
      dir = p.join(dir, part);
      switch (FileSystemEntity.typeSync(dir, followLinks: false)) {
        case FileSystemEntityType.directory:
          break;
        case FileSystemEntityType.notFound:
          Directory(dir).createSync();
        default:
          throw FileSystemException('Not a folder', dir);
      }
    }
  }

  void _expect(String path, FileInfo? expected) {
    if (stat(path) != expected) throw FileChangedException();
    if (expected == null &&
        FileSystemEntity.typeSync(absolute(path), followLinks: false) != FileSystemEntityType.notFound) {
      throw FileSystemException('Something else is in the way', absolute(path));
    }
  }

  /// Puts [source] at [path], if the file there is still as [expected].
  FileInfo replace(String path, File source, FileInfo? expected) {
    _prepareParent(path);
    _expect(path, expected);
    if (expected != null) copyMode(path, source);
    source.renameSync(absolute(path));
    return stat(path) ?? (throw FileChangedException());
  }

  /// Moves a local file, if both ends are still as expected. With [caseOnly], both are the same file here.
  FileInfo move(String from, FileInfo expectedFrom, String to, FileInfo? expectedTo, {required bool caseOnly}) {
    _prepareParent(to);
    _expect(from, expectedFrom);
    if (!caseOnly) _expect(to, expectedTo);
    if (expectedTo != null) copyMode(to, File(absolute(from)));
    if (caseOnly) {
      respell(from, to);
    } else {
      File(absolute(from)).renameSync(absolute(to));
      _removeEmptyParents(from);
    }
    return stat(to) ?? (throw FileChangedException());
  }

  /// Changes the spelling of a file or folder, where both names mean the same.
  void respell(String from, String to) {
    // Linux and Android ignore the wish if it is done in one step. Under the name in between, nothing is synced. If the
    // app is killed right then, everything that is on the server comes back from there.
    final between = p.join(p.dirname(absolute(to)), '$reservedPrefix-respell-${encodeBase64Url(randomBytes(9))}');
    final isFolder = FileSystemEntity.isDirectorySync(absolute(from));
    void rename(String a, String b) => isFolder ? Directory(a).renameSync(b) : File(a).renameSync(b);
    rename(absolute(from), between);
    try {
      rename(between, absolute(to));
    } on FileSystemException {
      rename(between, absolute(from));
      rethrow;
    }
  }

  /// Gives [target] the permissions of the file at [path], which it is about to replace.
  void copyMode(String path, File target) {
    if (!_hasModes) return;
    final mode = FileStat.statSync(absolute(path)).mode & _allModes;
    if (mode != target.statSync().mode & _allModes) setMode(target.path, mode);
  }

  /// A free name next to [path], for what [device] has changed at the same time as another one.
  String conflictPath(String path, String device) {
    final now = DateTime.now().toIso8601String().substring(0, 19).replaceAll(':', '-').replaceAll('T', ' ');
    final name = device.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
    final folder = p.posix.dirname(path) == '.' ? '' : '${p.posix.dirname(path)}/';
    final extension = p.posix.extension(path);
    for (var i = 1; ; i++) {
      final end = ' (conflict $name $now${i == 1 ? '' : ' $i'})$extension';
      final stem = p.posix.basenameWithoutExtension(path).runes.toList();
      while (stem.length > 1 && utf8.encode('${String.fromCharCodes(stem)}$end').length > _maxNameBytes) {
        stem.removeLast();
      }
      final candidate = '$folder${String.fromCharCodes(stem)}$end';
      if (FileSystemEntity.typeSync(absolute(candidate), followLinks: false) == FileSystemEntityType.notFound) {
        return candidate;
      }
    }
  }

  void delete(String path, FileInfo expected) {
    _expect(path, expected);
    File(absolute(path)).deleteSync();
    _removeEmptyParents(path);
  }

  void _removeEmptyParents(String path) {
    var dir = p.posix.dirname(path);
    while (dir != '.') {
      try {
        // Fails if the folder is not empty, which is the point.
        Directory(absolute(dir)).deleteSync();
      } on FileSystemException {
        return;
      }
      dir = p.posix.dirname(dir);
    }
  }
}

// Android's shared storage has no permissions of its own, and on Windows they come from the folder.
final _hasModes = Platform.isLinux || Platform.isMacOS;

/// Sets the permissions of a file or folder, where the system has them.
void setMode(String path, int mode) {
  if (!_hasModes) return;
  final result = Process.runSync('chmod', [mode.toRadixString(8), path]);
  if (result.exitCode != 0) throw FileSystemException('Could not set the permissions', path);
}

/// Fills [length] bytes from [position], or fewer at the end of the file.
Future<Uint8List> readChunk(RandomAccessFile file, int position, [int length = chunkSize]) async {
  // Most files are far smaller than a chunk, and clearing a large buffer takes longer than reading them.
  final buffer = Uint8List(min(length, max(0, await file.length() - position)));
  await file.setPosition(position);
  var filled = 0;
  while (filled < buffer.length) {
    final n = await file.readInto(buffer, filled);
    if (n == 0) break;
    filled += n;
  }
  return Uint8List.sublistView(buffer, 0, filled);
}
