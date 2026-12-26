import 'dart:io';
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
  final files = <String, FileInfo>{};

  /// Folders that could not be read. Their files must not be mistaken for deleted ones.
  final unreadable = <String>[];

  /// Files whose names cannot be handled.
  final badNames = <String>[];

  bool isUnreadable(String path) => unreadable.any((dir) => dir.isEmpty || path.startsWith('$dir/'));
}

/// The synced folder. All paths are relative, with `/` between the parts.
class LocalFolder {
  LocalFolder(this.root);

  final String root;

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

  Future<ScanResult> scan() async {
    final result = ScanResult();
    await _scan('', result);
    return result;
  }

  Future<void> _scan(String dir, ScanResult result) async {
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
      if (entry is Link) continue;
      if (!isValidPath(path, windows: Platform.isWindows)) {
        result.badNames.add(path);
      } else if (entry is Directory) {
        await _scan(path, result);
      } else {
        final info = stat(path);
        if (info != null) result.files[path] = info;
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
    return File(p.join(_tmp.path, name));
  }

  /// Creates the folders above [path], and refuses to go through links out of the synced folder.
  void _prepareParent(String path) {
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
    source.renameSync(absolute(path));
    return stat(path) ?? (throw FileChangedException());
  }

  /// Moves a local file, if both ends are still as expected.
  FileInfo move(String from, FileInfo expectedFrom, String to, FileInfo? expectedTo, {required bool caseOnly}) {
    _prepareParent(to);
    _expect(from, expectedFrom);
    if (!caseOnly) _expect(to, expectedTo);
    File(absolute(from)).renameSync(absolute(to));
    if (!caseOnly) _removeEmptyParents(from);
    return stat(to) ?? (throw FileChangedException());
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

/// Fills [length] bytes from [position], or fewer at the end of the file.
Future<Uint8List> readChunk(RandomAccessFile file, int position, [int length = chunkSize]) async {
  await file.setPosition(position);
  final buffer = Uint8List(length);
  var filled = 0;
  while (filled < length) {
    final n = await file.readInto(buffer, filled);
    if (n == 0) break;
    filled += n;
  }
  return Uint8List.sublistView(buffer, 0, filled);
}
