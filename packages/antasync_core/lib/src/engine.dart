import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'api.dart';
import 'config.dart';
import 'crypto.dart';
import 'files.dart';
import 'manifest.dart';
import 'state.dart';

/// Why a file, or the whole sync, needs attention.
enum IssueKind { unreadable, badName, caseCollision, link, fileError, damaged }

typedef SyncIssue = ({IssueKind kind, String path, String detail});

/// Progress of a running sync.
typedef SyncProgress = ({int done, int total, String path});

class SyncReport {
  int uploaded = 0;
  int downloaded = 0;
  int deleted = 0;

  /// Names of the copies made for files that were changed on two devices.
  final conflicts = <String>[];
  final issues = <SyncIssue>[];
}

/// Someone else (another window, the command line) is syncing this folder right now.
class SyncBusyException implements Exception {}

/// The synced folder is not there, for example because a drive is not mounted.
class FolderMissingException implements Exception {}

class SyncCancelledException implements Exception {}

/// So many files are gone at once that it looks like an accident. Nothing was deleted elsewhere.
class MassDeletionException implements Exception {
  MassDeletionException(this.count, this.total);
  final int count;
  final int total;
}

/// The server offers an older state than it did before, for example after a restored backup.
class ServerRollbackException implements Exception {}

/// Brings a folder and its vault to the same state.
class SyncEngine {
  SyncEngine({required DeviceConfig config, required this.keys, required String statePath, this.onProgress})
    : _device = config.deviceName,
      _folder = LocalFolder(config.folder),
      _api = Api(config.server, config.token),
      _state = SyncState(statePath);

  static const _parallelFiles = 4;
  static const _maxPasses = 5;

  final VaultKeys keys;
  final void Function(SyncProgress)? onProgress;
  final String _device;
  final LocalFolder _folder;
  final Api _api;
  final SyncState _state;
  late final bool _caseInsensitive = _folder.detectCaseInsensitive();
  bool _cancelled = false;
  bool _lastPass = false;

  DateTime? get lastSync => _state.lastSync;

  /// Waits up to [waitSeconds] for changes from other devices. True if there are any.
  Future<bool> waitForRemoteChange(int waitSeconds) async {
    final page = await _api.changes(_state.cursor, epoch: _state.epoch, waitSeconds: waitSeconds);
    return page.changes.isNotEmpty || page.head < _state.cursor;
  }

  /// Makes a running sync stop at the next chunk. The engine cannot be used afterwards.
  void cancel() {
    _cancelled = true;
    _api.close();
  }

  void close() {
    cancel();
    _state.close();
  }

  void _checkCancelled() {
    if (_cancelled) throw SyncCancelledException();
  }

  /// One full sync. Errors of single files end up in the report; anything that stops the sync is thrown.
  Future<SyncReport> sync({bool allowMassDeletion = false}) async {
    if (!_folder.exists) throw FolderMissingException();
    final lease = _state.acquireLease();
    if (lease == null) throw SyncBusyException();
    try {
      final report = SyncReport();
      for (var pass = 1; ; pass++) {
        _lastPass = pass == _maxPasses;
        await _pull();
        if (pass == 1) await _retryUnreadable();
        final settled = await _pass(report, allowMassDeletion);
        // What this pass sent comes back as a change; anything beyond that needs another pass.
        final news = await _pull();
        if ((settled && !news) || _lastPass) break;
        report.issues.clear();
      }
      if (report.issues.isEmpty) _folder.clearTemp();
      _state.lastSync = DateTime.now();
      return report;
    } on OfflineException {
      _checkCancelled();
      rethrow;
    } finally {
      lease.release();
    }
  }

  // --- Server to state ----------------------------------------------------------------------

  Future<ChangePage> _changes() async {
    final cursor = _state.cursor;
    try {
      final page = await _api.changes(cursor, epoch: _state.epoch);
      if (page.head < cursor) throw ServerRollbackException();
      return page;
    } on ApiException catch (e) {
      if (e.code == 'rolled-back') throw ServerRollbackException();
      rethrow;
    }
  }

  /// Fetches and verifies new versions. One that makes no sense is noted, and does not hold up the others. True if there was one this device did not know.
  Future<bool> _pull() async {
    var news = false;
    while (true) {
      _checkCancelled();
      final page = await _changes();

      final remotes = <Remote>[];
      final unreadable = <RemoteChange>[];
      for (final change in page.changes) {
        try {
          final manifest = await keys.openManifest(change.fileId, change.rev, change.meta);
          remotes.add((fileId: change.fileId, rev: change.rev, manifest: manifest));
        } on DecryptionException {
          unreadable.add(change);
        }
      }
      _state.transaction(() {
        for (final remote in remotes) {
          news = _accept(remote) || news;
        }
        for (final change in unreadable) {
          _state.setUnreadable(change.fileId, change.rev);
        }
        _state.setCursor(page.cursor, page.epoch);
      });
      if (!page.more) return news;
    }
  }

  /// Notes a verified version. True if this device did not know it.
  bool _accept(Remote remote) {
    final known = _state.remote(remote.manifest.path);
    if (known != null) {
      if (remote.rev < known.rev) throw ServerRollbackException();
      if (remote.rev == known.rev) {
        // The same revision with another content comes from another history.
        if (!remote.manifest.sameContent(known.manifest)) throw ServerRollbackException();
        return false;
      }
    }
    _state.setRemote(remote);
    return true;
  }

  /// Looks again at the versions that made no sense: this may be a newer version of the app by now.
  Future<void> _retryUnreadable() async {
    for (final MapEntry(key: fileId, value: rev) in _state.unreadable().entries) {
      _checkCancelled();
      try {
        final current = await _api.file(fileId);
        if (current.rev < rev) throw ServerRollbackException();
        final manifest = await keys.openManifest(fileId, current.rev, current.meta);
        _state.transaction(() => _accept((fileId: fileId, rev: current.rev, manifest: manifest)));
      } on DecryptionException {
        continue;
      } on ApiException catch (e) {
        if (e.status != 404) rethrow;
        _state.removeUnreadable(fileId);
      }
    }
  }

  /// The paths whose current version on the server makes no sense, or a description where the path is unknown.
  /// Nothing is done with them, because that could undo a change.
  Future<({Set<String> paths, List<String> others})> _unreadablePaths(Iterable<String> candidates) async {
    final ids = _state.unreadable().keys.toSet();
    final paths = <String>{};
    if (ids.isNotEmpty) {
      for (final path in candidates) {
        if (ids.remove(await keys.fileId(path))) paths.add(path);
      }
    }
    return (paths: paths, others: [for (final id in ids) 'Unknown file ${id.substring(0, 8)}']);
  }

  // --- Decisions ----------------------------------------------------------------------------

  /// Compares folder, last common state and server, and acts on every difference.
  /// False if something changed underneath and another pass is needed.
  Future<bool> _pass(SyncReport report, bool allowMassDeletion) async {
    final scan = await _folder.scan();
    if (!_folder.exists) throw FolderMissingException();
    final bases = _state.bases();
    final remotes = _state.remotes();
    for (final dir in scan.unreadable) {
      report.issues.add((kind: IssueKind.unreadable, path: dir, detail: ''));
    }
    for (final path in scan.badNames) {
      report.issues.add((kind: IssueKind.badName, path: path, detail: ''));
    }

    // Where `a` and `A` are the same file, this is how a file is spelled now.
    final spelling = {
      if (_caseInsensitive)
        for (final path in scan.files.keys) path.toLowerCase(): path,
    };
    final gone = [
      for (final path in bases.keys)
        if (!scan.files.containsKey(path) &&
            !spelling.containsKey(path.toLowerCase()) &&
            !scan.isUnreadable(path) &&
            scan.linkAt(path) == null &&
            !(remotes[path]?.manifest.deleted ?? false))
          path,
    ];
    final suspicious = scan.files.isEmpty ? gone.length > 1 : gone.length >= 10 && gone.length * 2 >= bases.length;
    if (suspicious && !allowMassDeletion) throw MassDeletionException(gone.length, bases.length);

    final localDeletes = <_LocalDelete>[];
    final remoteDeletes = <_Task>[];
    final downloads = <_Download>[];
    final others = <_Task>[];

    final all = {...scan.files.keys, ...bases.keys, ...remotes.keys};
    final unreadable = await _unreadablePaths(all);
    for (final path in unreadable.paths.followedBy(unreadable.others)) {
      report.issues.add((kind: IssueKind.damaged, path: path, detail: ''));
    }

    final links = <String>{};
    for (final path in all) {
      if (scan.isUnreadable(path) || unreadable.paths.contains(path)) continue;
      if (scan.linkAt(path) case final link?) {
        // The file is kept on the server: a link in its place does not mean that it was deleted.
        if (remotes[path]?.manifest.deleted ?? true) {
          _state.removeBase(path);
        } else if (links.add(link)) {
          report.issues.add((kind: IssueKind.link, path: link, detail: ''));
        }
        continue;
      }
      final local = scan.files[path];
      final base = bases[path];
      final remote = remotes[path];
      final isNew = remote != null && remote.rev > (base?.rev ?? 0);
      final live = remote != null && !remote.manifest.deleted;

      if (local == null) {
        if (isNew && live) {
          downloads.add(_Download(remote, null, null));
        } else if (base != null && isNew) {
          _state.removeBase(path);
        } else if (base != null) {
          final renamed = spelling[path.toLowerCase()];
          remoteDeletes.add((
            path: path,
            run: () => _deleteRemote(path, base, report, renamed == null ? null : scan.files[renamed]),
          ));
        }
      } else if (base != null && local.matches(base)) {
        if (!isNew) continue;
        if (!live) {
          localDeletes.add(_LocalDelete(path, local, base.content));
        } else if (remote.manifest.content == base.content) {
          _state.setBase(path, _base(remote.rev, local, base.content));
        } else {
          downloads.add(_Download(remote, local, base.content));
        }
      } else {
        others.add((path: path, run: () => _localChange(path, local, base, isNew ? remote : null, remote, report)));
      }
    }

    // Before anything else is done with a path from the server.
    downloads.removeWhere((d) {
      if (isValidPath(d.path, windows: Platform.isWindows) && !d.path.split('/').any(isIgnoredName)) return false;
      report.issues.add((kind: IssueKind.badName, path: d.path, detail: ''));
      return true;
    });
    final collisions = _caseInsensitive ? _collisions(downloads, localDeletes, scan, remotes) : const <String>{};
    for (final path in collisions) {
      report.issues.add((kind: IssueKind.caseCollision, path: path, detail: ''));
    }
    downloads.removeWhere((d) => collisions.contains(d.path));
    _applyMoves(downloads, localDeletes, report);

    // Deletions first, so that a file can take the place of a folder and the other way round.
    final phases = <List<_Task>>[
      [for (final d in localDeletes) (path: d.path, run: () => _deleteLocal(d, report))],
      remoteDeletes,
      [...others, for (final d in downloads) (path: d.path, run: () => _download(d, report))],
    ];
    final total = phases.fold(0, (sum, phase) => sum + phase.length);
    var done = 0;
    var settled = true;
    for (final phase in phases) {
      final ok = await _runAll(phase, report, (path) => onProgress?.call((done: ++done, total: total, path: path)));
      settled = settled && ok;
    }
    return settled;
  }

  Base _base(int rev, FileInfo info, String content) =>
      (rev: rev, size: info.size, modifiedUs: info.modifiedUs, changedUs: info.changedUs, content: content);

  /// Downloads that would overwrite a file whose name differs only in case, or end up in a folder spelled differently.
  Set<String> _collisions(
    List<_Download> downloads,
    List<_LocalDelete> deletes,
    ScanResult scan,
    Map<String, Remote> remotes,
  ) {
    final deleted = {for (final d in deletes) d.path};
    final taken = <String, String>{};
    bool isTaken(String path) =>
        _withParents(path).any((part) => taken.putIfAbsent(part.toLowerCase(), () => part) != part);
    for (final path in scan.files.keys) {
      if (!deleted.contains(path)) isTaken(path);
    }
    return {
      for (final d in downloads)
        if (isTaken(d.path)) d.path,
    };
  }

  Iterable<String> _withParents(String path) sync* {
    for (var part = path; part != '.'; part = p.posix.dirname(part)) {
      yield part;
    }
  }

  /// A file that was renamed elsewhere shows up as one deletion and one download with the same
  /// content. Moving it here saves the transfer.
  void _applyMoves(List<_Download> downloads, List<_LocalDelete> deletes, SyncReport report) {
    final byContent = <String, _LocalDelete>{
      for (final d in deletes)
        if (d.content.isNotEmpty) d.content: d,
    };
    downloads.removeWhere((download) {
      final source = byContent[download.remote.manifest.content];
      if (source == null) return false;
      try {
        final info = _folder.move(
          source.path,
          source.info,
          download.path,
          download.local,
          caseOnly: _caseInsensitive && source.path.toLowerCase() == download.path.toLowerCase(),
        );
        _state.transaction(() {
          _state.removeBase(source.path);
          _state.setBase(download.path, _base(download.remote.rev, info, source.content));
        });
      } on FileSystemException {
        return false;
      } on FileChangedException {
        return false;
      }
      byContent.remove(source.content);
      deletes.remove(source);
      report.downloaded++;
      return true;
    });
  }

  /// Runs the tasks, a few at a time. Trouble with one file does not hold up the others.
  Future<bool> _runAll(List<_Task> tasks, SyncReport report, void Function(String) onDone) async {
    var next = 0;
    var settled = true;
    Object? fatal;
    StackTrace? fatalTrace;
    Future<void> worker() async {
      while (next < tasks.length && fatal == null) {
        final task = tasks[next++];
        try {
          _checkCancelled();
          await task.run();
        } on FileChangedException {
          settled = false;
        } on FileSystemException catch (e) {
          report.issues.add((kind: IssueKind.fileError, path: task.path, detail: e.osError?.message ?? e.message));
        } on DecryptionException {
          report.issues.add((kind: IssueKind.damaged, path: task.path, detail: ''));
        } on ApiException catch (e, trace) {
          // Another device was faster, or the version is already gone. Fetch the news and look again.
          if (e.status == 409 || e.status == 422 || e.status == 404) {
            settled = false;
            // Still missing after several looks: the server has lost it.
            if (_lastPass && e.status == 404) {
              report.issues.add((kind: IssueKind.damaged, path: task.path, detail: ''));
            }
          } else {
            fatal = e;
            fatalTrace = trace;
          }
        } on Object catch (e, trace) {
          fatal = e;
          fatalTrace = trace;
        }
        onDone(task.path);
      }
    }

    await Future.wait([for (var i = 0; i < _parallelFiles; i++) worker()]);
    if (fatal != null) Error.throwWithStackTrace(fatal!, fatalTrace!);
    return settled;
  }

  // --- Actions ------------------------------------------------------------------------------

  Future<void> _deleteLocal(_LocalDelete d, SyncReport report) async {
    _folder.delete(d.path, d.info);
    _state.removeBase(d.path);
    report.deleted++;
  }

  /// [renamed] is the file that is found under the same name, because it is only spelled differently now.
  Future<void> _deleteRemote(String path, Base base, SyncReport report, FileInfo? renamed) async {
    if (_folder.stat(path) != renamed) throw FileChangedException();
    if (_folder.isInaccessible(path)) throw FileSystemException('Cannot be read', path);
    await _commit(
      Manifest.deletion(path: path, modifiedMs: DateTime.now().millisecondsSinceEpoch, device: _device),
      base.rev,
      () => _state.removeBase(path),
    );
    report.deleted++;
  }

  Future<void> _commit(Manifest manifest, int baseRev, void Function() updateBase) async {
    final fileId = await keys.fileId(manifest.path);
    final rev = baseRev + 1;
    final meta = await keys.sealMeta(fileId, rev, manifest.toJson());
    await _api.commit(fileId, baseRev: baseRev, meta: meta, chunks: manifest.chunks);
    _state.transaction(() {
      _state.setRemote((fileId: fileId, rev: rev, manifest: manifest));
      updateBase();
    });
  }

  /// A local file that is new, or not as it was at the last sync. [news] is what the server has
  /// that this device has not applied yet, [remote] the newest version either way.
  Future<void> _localChange(
    String path,
    FileInfo local,
    Base? base,
    Remote? news,
    Remote? remote,
    SyncReport report,
  ) async {
    final chunks = await _hash(path, local);
    final content = chunks.join('.');

    if (news != null && !news.manifest.deleted && news.manifest.content == content) {
      _state.setBase(path, _base(news.rev, local, content));
      return;
    }
    if (base != null && base.content == content) {
      // Only touched. Whatever the server has can be applied as if nothing had happened here.
      if (news == null) {
        _state.setBase(path, _base(base.rev, local, content));
      } else if (news.manifest.deleted) {
        await _deleteLocal(_LocalDelete(path, local, content), report);
      } else {
        await _download(_Download(news, local, content), report);
      }
      return;
    }
    if (news != null && !news.manifest.deleted) {
      // Both sides changed: keep both. The copy goes up as a new file in the next pass.
      final copy = _conflictName(path);
      _folder.move(path, local, copy, null, caseOnly: false);
      _state.removeBase(path);
      report.conflicts.add(copy);
      await _download(_Download(news, null, null), report);
      throw FileChangedException();
    }
    await _upload(path, local, chunks, remote);
    report.uploaded++;
  }

  String _conflictName(String path) {
    final now = DateTime.now().toIso8601String().substring(0, 19).replaceAll(':', '-').replaceAll('T', ' ');
    final device = _device.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
    final stem = p.posix.withoutExtension(path);
    final extension = p.posix.extension(path);
    for (var i = 1; ; i++) {
      final candidate = '$stem (conflict $device $now${i == 1 ? '' : ' $i'})$extension';
      if (FileSystemEntity.typeSync(_folder.absolute(candidate), followLinks: false) == FileSystemEntityType.notFound) {
        return candidate;
      }
    }
  }

  Future<List<String>> _hash(String path, FileInfo expected) async {
    final chunks = <String>[];
    final file = await File(_folder.absolute(path)).open();
    try {
      for (var position = 0; position < expected.size; position += chunkSize) {
        _checkCancelled();
        chunks.add(await keys.chunkId(await readChunk(file, position)));
      }
    } finally {
      await file.close();
    }
    if (_folder.stat(path) != expected) throw FileChangedException();
    return chunks;
  }

  Future<void> _upload(String path, FileInfo local, List<String> chunks, Remote? remote) async {
    final baseRev = remote?.rev ?? 0;
    final positions = <String, int>{for (var i = 0; i < chunks.length; i++) chunks[i]: i * chunkSize};
    final ids = positions.keys.toList();
    final file = await File(_folder.absolute(path)).open();
    try {
      for (var start = 0; start < ids.length; start += 1000) {
        for (final id in await _api.missingChunks(ids.sublist(start, min(start + 1000, ids.length)))) {
          _checkCancelled();
          final position = positions[id] ?? (throw ApiException(200, 'not-antasync'));
          final plaintext = await readChunk(file, position);
          if (await keys.chunkId(plaintext) != id) throw FileChangedException();
          await _api.putChunk(id, await keys.sealChunk(id, plaintext));
        }
      }
    } finally {
      await file.close();
    }
    if (_folder.stat(path) != local) throw FileChangedException();
    await _commit(
      Manifest(
        path: path,
        size: local.size,
        modifiedMs: local.modifiedUs ~/ 1000,
        chunks: chunks,
        device: _device,
        extra: remote?.manifest.extra ?? const {},
      ),
      baseRev,
      () => _state.setBase(path, _base(baseRev + 1, local, chunks.join('.'))),
    );
  }

  Future<void> _download(_Download d, SyncReport report) async {
    final manifest = d.remote.manifest;
    final tmp = _folder.tempFile('${d.remote.fileId}-${d.remote.rev}');
    final previous = d.local == null ? null : File(_folder.absolute(d.path));
    await fetchTo(tmp, manifest, _api, keys, previous: previous, previousChunks: d.content, onChunk: _checkCancelled);
    final info = _folder.replace(d.path, tmp, d.local);
    _state.setBase(d.path, _base(d.remote.rev, info, manifest.content));
    report.downloaded++;
  }
}

typedef _Task = ({String path, Future<void> Function() run});

class _LocalDelete {
  _LocalDelete(this.path, this.info, this.content);
  final String path;
  final FileInfo info;
  final String content;
}

class _Download {
  _Download(this.remote, this.local, this.content);
  final Remote remote;

  /// The file this replaces, and its content.
  final FileInfo? local;
  final String? content;
  String get path => remote.manifest.path;
}

/// Writes a version to [target]. Continues an interrupted download, and takes chunks that did not
/// change from [previous] instead of the server. Every chunk is verified, wherever it comes from.
Future<void> fetchTo(
  File target,
  Manifest manifest,
  Api api,
  VaultKeys keys, {
  File? previous,
  String? previousChunks,
  void Function()? onChunk,
}) async {
  final chunks = manifest.chunks;
  final old = previousChunks == null || previousChunks.isEmpty ? const <String>[] : previousChunks.split('.');
  RandomAccessFile? source;
  final out = await target.open(mode: FileMode.append);
  try {
    if (previous != null && old.isNotEmpty) source = await previous.open();
    var index = 0;
    final existing = await out.length();
    while (index < chunks.length && (index + 1) * chunkSize <= existing) {
      if (await keys.chunkId(await readChunk(out, index * chunkSize)) != chunks[index]) break;
      index++;
    }
    await out.truncate(index * chunkSize);
    await out.setPosition(index * chunkSize);

    for (; index < chunks.length; index++) {
      onChunk?.call();
      final id = chunks[index];
      Uint8List? data;
      if (source != null && index < old.length && old[index] == id) {
        final local = await readChunk(source, index * chunkSize);
        if (await keys.chunkId(local) == id) data = local;
      }
      data ??= await keys.openChunk(id, await api.getChunk(id));
      await out.writeFrom(data);
    }
    if (await out.length() != manifest.size) throw DecryptionException('size');
    await out.flush();
  } finally {
    await source?.close();
    await out.close();
  }
  try {
    target.setLastModifiedSync(DateTime.fromMillisecondsSinceEpoch(manifest.modifiedMs));
  } on FileSystemException {
    // Some storage does not allow it. The time is a nicety, not part of the content.
  }
}
