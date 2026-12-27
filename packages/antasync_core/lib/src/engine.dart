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
enum IssueKind {
  unreadable,
  badName,
  caseCollision,
  link,
  fileError,
  damaged,
  quota,
  changing,

  /// A shared folder was deleted here. Its files are still there for the others.
  sharedFolderGone,

  /// The server refuses a shared folder, for example because its owner is locked.
  sharedFolderRefused,
}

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

  /// Shared folders of this vault that others want to get into.
  final requests = <String>[];
}

/// Someone else (another window, the command line) is syncing this folder right now.
class SyncBusyException implements Exception {}

/// The synced folder is not there, for example because a drive is not mounted.
class FolderMissingException implements Exception {}

class SyncCancelledException implements Exception {}

/// The file does not fit into the vault any more.
class QuotaException implements Exception {
  QuotaException({required this.othersPending});

  /// Whether other uploads were under way, so that it may have looked fuller than it is.
  final bool othersPending;
}

/// So many files are gone at once that it looks like an accident. Nothing was deleted elsewhere.
class MassDeletionException implements Exception {
  MassDeletionException(this.count, this.total);
  final int count;
  final int total;
}

/// The server offers an older state than it did before, for example after a restored backup.
class ServerRollbackException implements Exception {}

/// Brings a folder and its vault to the same state, or a shared folder and what the server has of it.
class SyncEngine {
  /// With [folderId], for the shared folder at [root].
  SyncEngine({
    required DeviceConfig config,
    required this.keys,
    required String statePath,
    String? folderId,
    String? root,
    this.onProgress,
  }) : _device = config.deviceName,
       _folder = LocalFolder(root ?? config.folder),
       _api = Api(config.server, config.token, folderId),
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

  /// The encrypted size of each chunk that uploads under way have yet to send. Files may share chunks.
  final _pending = <String, int>{};

  DateTime? get lastSync => _state.lastSync;

  /// The folders in this one that are shared, and have an engine of their own. This one does not touch them.
  Set<String> _shared = const {};

  /// The same as they are really spelled.
  Set<String> _sharedPaths = const {};

  bool _isShared(String path) =>
      _shared.isNotEmpty &&
      withParents(path).any((part) => _shared.contains(_caseInsensitive ? part.toLowerCase() : part));

  /// Waits up to [waitSeconds] for changes from other devices, or of the shared folders. True if there are any. Ends early
  /// if [api] is closed, which has to be for the same files.
  Future<bool> waitForRemoteChange(int waitSeconds, Api api, {String? folders}) async {
    final page = await api.changes(_state.cursor, epoch: _state.epoch, waitSeconds: waitSeconds, folders: folders);
    return page.changes.isNotEmpty || page.head < _state.cursor || (folders != null && page.folders != folders);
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

  /// One full sync. Errors of single files end up in the report; anything that stops the sync is thrown. [findShared] looks
  /// for the shared folders in this one before anything is changed.
  Future<SyncReport> sync({
    bool allowMassDeletion = false,
    Future<Iterable<String>> Function(SyncState)? findShared,
  }) async {
    if (!_folder.exists) throw FolderMissingException();
    final lease = _state.acquireLease();
    if (lease == null) throw SyncBusyException();
    try {
      final report = SyncReport();
      for (var pass = 1; ; pass++) {
        _lastPass = pass == _maxPasses;
        await _pull();
        if (pass == 1 && findShared != null) {
          _sharedPaths = {...await findShared(_state)};
          _shared = {for (final path in _sharedPaths) _caseInsensitive ? path.toLowerCase() : path};
        }
        if (pass == 1) await _retryUnreadable();
        final settled = await _pass(report, allowMassDeletion);
        // What this pass sent comes back as a change; anything beyond that needs another pass.
        final news = await _pull();
        if ((settled && !news) || _lastPass) break;
        report.issues.clear();
      }
      _state.keepRefused({
        for (final issue in report.issues)
          if (issue.kind == IssueKind.quota) issue.path,
      });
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
    final scan = await _folder.scan(ignoreCase: _caseInsensitive, except: _shared);
    if (!_folder.exists) throw FolderMissingException();
    final bases = _state.bases();
    final remotes = _state.remotes();
    if (_shared.isNotEmpty) {
      for (final path in bases.keys.where(_isShared).toList()) {
        bases.remove(path);
        // Should the folder be a normal one again some day, its files must not look as if they were deleted elsewhere.
        if (remotes[path]?.manifest.deleted ?? true) _state.removeBase(path);
      }
      remotes.removeWhere((path, remote) {
        if (!_isShared(path)) return false;
        // Another folder, where the case makes a difference.
        if (!remote.manifest.deleted && !withParents(path).any(_sharedPaths.contains)) {
          report.issues.add((kind: IssueKind.caseCollision, path: path, detail: ''));
        }
        return true;
      });
    }
    for (final dir in scan.unreadable) {
      report.issues.add((kind: IssueKind.unreadable, path: dir, detail: ''));
    }
    for (final path in scan.badNames) {
      report.issues.add((kind: IssueKind.badName, path: path, detail: ''));
    }

    // How a file is spelled now, where the case makes no difference.
    final spelling = {
      if (_caseInsensitive)
        for (final path in scan.files.keys) scan.key(path): path,
    };
    final gone = [
      for (final path in bases.keys)
        if (!scan.files.containsKey(path) &&
            !spelling.containsKey(scan.key(path)) &&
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
          final renamed = spelling[scan.key(path)];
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
    if (_caseInsensitive && await _respellFolders(downloads, localDeletes, scan, bases, remotes, report)) return false;
    final collisions = _caseInsensitive ? _collisions(downloads, localDeletes, scan) : const <String>{};
    for (final path in collisions) {
      report.issues.add((kind: IssueKind.caseCollision, path: path, detail: ''));
    }
    downloads.removeWhere((d) => collisions.contains(d.path));
    // A file that cannot arrive under its new name stays under the old one.
    final kept = {for (final path in collisions) scan.key(path)};
    localDeletes.removeWhere((d) => kept.contains(scan.key(d.path)));
    _applyMoves(downloads, localDeletes, report);

    // Deletions first, so that a file can take the place of a folder and the other way round.
    final phases = <List<_Task>>[
      [for (final d in localDeletes) (path: d.path, run: () => _deleteLocal(d, report))],
      remoteDeletes,
      [...others, for (final d in downloads) (path: d.path, run: () => _download(d, report))],
    ];
    final total = phases.fold(0, (sum, phase) => sum + phase.length);
    var done = 0;
    // What was in the way may be deleted now.
    var settled = collisions.isEmpty || localDeletes.isEmpty;
    for (final phase in phases) {
      final ok = await _runAll(phase, report, (path) => onProgress?.call((done: ++done, total: total, path: path)));
      settled = settled && ok;
    }
    return settled;
  }

  Base _base(int rev, FileInfo info, String content) =>
      (rev: rev, size: info.size, modifiedUs: info.modifiedUs, changedUs: info.changedUs, content: content);

  /// Where the case makes no difference, `Folder` has to become `folder` before files can arrive in `folder`. Otherwise
  /// they would seem to be renamed here, and the other devices would get the old spelling back. A folder keeps its
  /// spelling as long as the server has files under it. True if a folder was changed, and everything has to be looked at
  /// again.
  Future<bool> _respellFolders(
    List<_Download> downloads,
    List<_LocalDelete> deletes,
    ScanResult scan,
    Map<String, Base> bases,
    Map<String, Remote> remotes,
    SyncReport report,
  ) async {
    final live = <String, Remote>{};
    final liveFolders = <String>{};
    for (final MapEntry(key: path, value: remote) in remotes.entries) {
      if (remote.manifest.deleted) continue;
      live.putIfAbsent(scan.key(path), () => remote);
      liveFolders.addAll(withParents(path).skip(1));
    }
    // The old spelling of a folder, and the new one. Those further out come first.
    final folders = <String, String>{};
    for (final download in downloads) {
      for (final wanted in withParents(download.path).skip(1).toList().reversed) {
        final current = scan.folders[scan.key(wanted)];
        if (current == null || current == wanted) continue;
        if (liveFolders.contains(current)) break;
        folders.putIfAbsent(current, () => wanted);
      }
    }
    if (folders.isEmpty) return false;
    bool isAffected(String path) => withParents(path).skip(1).any(folders.containsKey);

    // What was really deleted has to go first, because afterwards it would look like a new file.
    for (final d in deletes) {
      if (!isAffected(d.path) || live.containsKey(scan.key(d.path))) continue;
      try {
        await _deleteLocal(d, report);
      } on FileChangedException {
        return true;
      } on FileSystemException {
        return false;
      }
    }

    var changed = false;
    for (final MapEntry(key: from, value: to) in folders.entries) {
      // The folders above already have their new spelling, or keep the old one: both names lead there.
      if (!FileSystemEntity.isDirectorySync(_folder.absolute(from))) continue;
      try {
        _folder.respell(from, to);
        changed = true;
      } on FileSystemException {
        // The files are reported as collisions.
        return changed;
      }
    }
    if (!changed) return deletes.any((d) => isAffected(d.path));

    // The files are the same as before. Without this, they would be new ones, and conflict with those on the server.
    for (final MapEntry(key: path, value: base) in bases.entries) {
      if (!isAffected(path)) continue;
      final remote = live[scan.key(path)];
      if (remote == null) continue;
      final wanted = remote.manifest.path;
      if (p.posix.basename(path) != p.posix.basename(wanted) && scan.files.containsKey(path)) {
        try {
          _folder.respell('${p.posix.dirname(wanted)}/${p.posix.basename(path)}', wanted);
        } on FileSystemException {
          continue;
        }
      }
      final info = _folder.stat(wanted);
      if (info == null) continue;
      // Respelling a file may change the time of its last change.
      final untouched = scan.files[path]?.matches(base) ?? false;
      final rev = remote.manifest.content == base.content ? remote.rev : 0;
      _state.transaction(() {
        _state.removeBase(path);
        _state.setBase(
          wanted,
          untouched
              ? _base(rev, info, base.content)
              : (
                  rev: rev,
                  size: base.size,
                  modifiedUs: base.modifiedUs,
                  changedUs: base.changedUs,
                  content: base.content,
                ),
        );
      });
    }
    return true;
  }

  /// Downloads that would overwrite a file whose name differs only in case, or end up in a folder spelled differently.
  Set<String> _collisions(List<_Download> downloads, List<_LocalDelete> deletes, ScanResult scan) {
    final taken = {...scan.folders};
    final deleted = {for (final d in deletes) d.path};
    for (final path in scan.files.keys) {
      if (!deleted.contains(path)) taken[scan.key(path)] = path;
    }
    final result = <String>{};
    for (final d in downloads) {
      final parts = withParents(d.path).toList();
      if (parts.any((part) => (taken[scan.key(part)] ?? part) != part)) {
        result.add(d.path);
      } else {
        for (final part in parts) {
          taken[scan.key(part)] = part;
        }
      }
    }
    return result;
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
    final again = <_Task>[];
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
        } on QuotaException catch (e) {
          if (e.othersPending) {
            again.add(task);
            continue;
          }
          // Smaller files may still fit, and everything else goes on.
          report.issues.add((kind: IssueKind.quota, path: task.path, detail: ''));
        } on ApiException catch (e, trace) {
          // Another device was faster, or the version is already gone. Fetch the news and look again.
          if (e.code == 'quota-exceeded') {
            report.issues.add((kind: IssueKind.quota, path: task.path, detail: ''));
          } else if (e.status == 409 || e.status == 422 || e.status == 404) {
            settled = false;
            // Still missing after several looks: the server has lost it, or there is a newer version each time.
            if (_lastPass && e.status == 404) {
              final kind = await _isCurrent(task.path) ? IssueKind.damaged : IssueKind.changing;
              report.issues.add((kind: kind, path: task.path, detail: ''));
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
    // One at a time, when nothing else takes up room any more.
    tasks = again.toList();
    again.clear();
    next = 0;
    await worker();
    if (fatal != null) Error.throwWithStackTrace(fatal!, fatalTrace!);
    return settled;
  }

  /// Whether the version this device knows is still the newest. If the server keeps no older ones, the chunks of a version
  /// disappear as soon as there is a newer one.
  Future<bool> _isCurrent(String path) async {
    final known = _state.remote(path);
    if (known == null) return true;
    try {
      return (await _api.file(known.fileId)).rev == known.rev;
    } on Exception {
      return true;
    }
  }

  // --- Files that move to a shared folder -----------------------------------------------------

  Set<String> get livePaths => _state.livePathsBelow('').toSet();

  /// The folder at [folder] is shared now. Takes its files out of the vault, as far as they are in [arrived], which has
  /// their paths in the shared folder. What this device never had is put into the folder first, to be synced from there.
  /// Says in [report] what cannot be taken over.
  Future<({int added, int removed})> handOver(String folder, Set<String> arrived, SyncReport report) async {
    final live = _state.livePathsBelow('$folder/');
    var added = 0, removed = 0;
    if (live.isEmpty) return (added: 0, removed: 0);
    final lease = _state.acquireLease();
    if (lease == null) throw SyncBusyException();
    try {
      final bases = _state.basesBelow('$folder/');
      for (final path in live) {
        _checkCancelled();
        final remote = _state.remote(path)!;
        // The vault has the only copy: a link in its place does not mean that the file was deleted.
        if (withParents(path).any(_folder.isLink)) {
          report.issues.add((kind: IssueKind.link, path: path, detail: ''));
          continue;
        }
        try {
          if ((bases[path]?.rev ?? 0) < remote.rev) {
            await _addToShared(remote);
            added++;
          } else if (arrived.contains(path.substring(folder.length + 1)) ||
              (_folder.stat(path) == null && !_folder.isInaccessible(path))) {
            await _commit(
              Manifest.deletion(path: path, modifiedMs: DateTime.now().millisecondsSinceEpoch, device: _device),
              remote.rev,
              () => _state.removeBase(path),
            );
            // The content would count twice until the retention time is over.
            await _api.forgetHistory(remote.fileId);
            removed++;
          }
        } on ApiException catch (e) {
          // Another device was faster. The next sync looks again.
          if (e.status != 409 && e.status != 404) rethrow;
        } on FileSystemException {
          continue;
        } on FileChangedException {
          continue;
        } on DecryptionException {
          continue;
        }
      }
    } finally {
      lease.release();
    }
    return (added: added, removed: removed);
  }

  Future<void> _addToShared(Remote remote) async {
    final manifest = remote.manifest;
    final path = manifest.path;
    if (path.split('/').any(isIgnoredName)) throw FileSystemException('Unsafe path', path);
    final local = _folder.stat(path);
    if (local == null || (await _hash(path, local)).join('.') != manifest.content) {
      final tmp = _folder.tempFile('${remote.fileId}-${remote.rev}');
      await fetchTo(tmp, manifest, _api, keys, onChunk: _checkCancelled);
      _folder.replace(local == null ? path : _folder.conflictPath(path, _device), tmp, null);
    }
    _state.setBase(path, (rev: remote.rev, size: 0, modifiedUs: 0, changedUs: 0, content: manifest.content));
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
    final known = _state.refused(path, size: local.size, modifiedUs: local.modifiedUs, changedUs: local.changedUs);
    final chunks = known?.split('.') ?? await _hash(path, local);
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
      final copy = _folder.conflictPath(path, _device);
      _folder.move(path, local, copy, null, caseOnly: false);
      _state.removeBase(path);
      report.conflicts.add(copy);
      await _download(_Download(news, null, null), report);
      throw FileChangedException();
    }
    try {
      await _upload(path, local, chunks, remote);
    } on QuotaException {
      if (known == null) {
        _state.setRefused(path, content, size: local.size, modifiedUs: local.modifiedUs, changedUs: local.changedUs);
      }
      rethrow;
    }
    report.uploaded++;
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
    final mine = <String>{};
    final file = await File(_folder.absolute(path)).open();
    try {
      int sealedSize(String id) => min(chunkSize, local.size - positions[id]!) + sealOverhead;
      final missing = <String>[];
      int? free;
      for (var start = 0; start < ids.length; start += 1000) {
        _checkCancelled();
        final answer = await _api.missingChunks(ids.sublist(start, min(start + 1000, ids.length)));
        if (!answer.missing.every(positions.containsKey)) throw ApiException(200, 'not-antasync');
        missing.addAll(answer.missing);
        free = answer.free;
      }
      // Looked at first, because half a file would take up the rest of the room until the server cleans up. The versions
      // take up some as well: 214 bytes for each chunk, and a bit for the path.
      final metadata = 1200 + path.length * 4 + chunks.length * 214;
      final needed = missing.where((id) => !_pending.containsKey(id)).fold(0, (sum, id) => sum + sealedSize(id));
      final taken = _pending.values.fold(0, (sum, size) => sum + size);
      if (free != null && missing.isNotEmpty && needed + metadata > free - taken) {
        throw QuotaException(othersPending: _pending.isNotEmpty);
      }
      for (final id in missing) {
        if (_pending.containsKey(id)) continue;
        _pending[id] = sealedSize(id);
        mine.add(id);
      }
      for (final id in missing) {
        _checkCancelled();
        final plaintext = await readChunk(file, positions[id]!);
        if (await keys.chunkId(plaintext) != id) throw FileChangedException();
        await _api.putChunk(id, await keys.sealChunk(id, plaintext));
        _pending.remove(id);
      }
    } on ApiException catch (e) {
      // Another device was faster.
      if (e.code == 'quota-exceeded') throw QuotaException(othersPending: false);
      rethrow;
    } finally {
      mine.forEach(_pending.remove);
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
