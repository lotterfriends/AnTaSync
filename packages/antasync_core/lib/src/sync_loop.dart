import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:watcher/watcher.dart';

import 'api.dart';
import 'engine.dart';
import 'manifest.dart';
import 'vault_engine.dart';

enum SyncPhase { starting, syncing, idle, offline, busy, needsAttention }

/// Problems that stop the sync until the user does something.
enum SyncProblem { signedOut, notApproved, folderMissing, massDeletion, serverRollback, damagedData, serverError }

/// What the user gets to see. Plain data, so that it can cross isolates.
class SyncStatus {
  const SyncStatus(
    this.phase, {
    this.lastSync,
    this.progress,
    this.problem,
    this.detail = '',
    this.issues = const [],
    this.requests = const [],
  });

  final SyncPhase phase;
  final DateTime? lastSync;
  final SyncProgress? progress;
  final SyncProblem? problem;
  final String detail;
  final List<SyncIssue> issues;

  /// Shared folders of this user that others want to get into.
  final List<String> requests;
}

/// Translates what [SyncEngine.sync] throws, or returns null for a bug.
SyncStatus? statusForError(Object error, DateTime? lastSync) {
  SyncStatus stopped(SyncProblem problem, [String detail = '']) =>
      SyncStatus(SyncPhase.needsAttention, lastSync: lastSync, problem: problem, detail: detail);
  return switch (error) {
    OfflineException() => SyncStatus(SyncPhase.offline, lastSync: lastSync),
    SyncBusyException() => SyncStatus(SyncPhase.busy, lastSync: lastSync),
    AuthException() => stopped(SyncProblem.signedOut),
    FolderMissingException() => stopped(SyncProblem.folderMissing),
    MassDeletionException(:final count, :final total) => stopped(SyncProblem.massDeletion, '$count/$total'),
    ServerRollbackException() => stopped(SyncProblem.serverRollback),
    NotApprovedException(:final shortVaultId) => stopped(SyncProblem.notApproved, shortVaultId),
    ApiException(:final status, :final code) => stopped(SyncProblem.serverError, '$status $code'),
    _ => null,
  };
}

/// Keeps a folder in sync until stopped: on local changes, on news from the server, and from
/// time to time in case a notification got lost.
class SyncLoop {
  SyncLoop(this._engine, this._folder);

  static const _settleTime = Duration(seconds: 1);
  static const _rescanInterval = Duration(minutes: 10);
  static const _longPollSeconds = 45;

  final VaultEngine _engine;
  final String _folder;
  final _status = StreamController<SyncStatus>.broadcast();
  final _done = Completer<void>();
  StreamSubscription<WatchEvent>? _watch;
  Timer? _settle;
  Completer<void> _wake = Completer();
  bool _allowMassDeletion = false;
  bool _stopped = false;

  Stream<SyncStatus> get status => _status.stream;

  /// Syncs now instead of waiting for the next occasion.
  void syncNow({bool allowMassDeletion = false}) {
    _allowMassDeletion = _allowMassDeletion || allowMassDeletion;
    if (!_wake.isCompleted) _wake.complete();
  }

  Future<void> stop() {
    _stopped = true;
    _engine.cancel();
    syncNow();
    return _done.future;
  }

  void progress(SyncProgress progress) =>
      _emit(SyncStatus(SyncPhase.syncing, lastSync: _engine.lastSync, progress: progress));

  void _emit(SyncStatus status) {
    if (!_stopped) _status.add(status);
  }

  Future<void> run() async {
    var failures = 0;
    _emit(SyncStatus(SyncPhase.starting, lastSync: _engine.lastSync));
    while (!_stopped) {
      _wake = Completer();
      _startWatching();
      final allowMassDeletion = _allowMassDeletion;
      _allowMassDeletion = false;
      Duration pause;
      try {
        _emit(SyncStatus(SyncPhase.syncing, lastSync: _engine.lastSync));
        final report = await _engine.sync(allowMassDeletion: allowMassDeletion);
        failures = 0;
        _emit(SyncStatus(SyncPhase.idle, lastSync: _engine.lastSync, issues: report.issues, requests: report.requests));
        // Without a working watcher, look more often. Not for a full vault: every look reads the files again.
        pause = _watch == null || report.issues.any((issue) => issue.kind != IssueKind.quota)
            ? const Duration(minutes: 1)
            : _rescanInterval;
        unawaited(_listenForNews(_wake));
      } on SyncCancelledException {
        break;
      } on Object catch (error, trace) {
        if (_stopped) break;
        failures++;
        final status = statusForError(error, _engine.lastSync);
        if (status == null) stderr.writeln('$error\n$trace');
        _emit(
          status ??
              SyncStatus(
                SyncPhase.needsAttention,
                lastSync: _engine.lastSync,
                problem: SyncProblem.damagedData,
                detail: '$error',
              ),
        );
        pause = status?.phase == SyncPhase.busy
            ? const Duration(seconds: 5)
            : Duration(seconds: (5 << (failures - 1).clamp(0, 6)).clamp(5, 300));
      }
      await _wake.future.timeout(pause, onTimeout: () {});
    }
    _settle?.cancel();
    await _watch?.cancel();
    _engine.close();
    await _status.close();
    _done.complete();
  }

  /// Holds a request open that the server answers as soon as another device changes something.
  Future<void> _listenForNews(Completer<void> wake) async {
    while (!_stopped && !wake.isCompleted) {
      try {
        if (await _engine.waitForRemoteChange(_longPollSeconds)) {
          if (!wake.isCompleted) wake.complete();
          return;
        }
      } on Object {
        if (_stopped || wake.isCompleted) return;
        // Let the sync find out what is wrong and report it.
        await Future<void>.delayed(const Duration(seconds: 5));
        if (!wake.isCompleted) wake.complete();
        return;
      }
    }
  }

  void _startWatching() {
    if (_watch != null || !Directory(_folder).existsSync()) return;
    final watcher = DirectoryWatcher(_folder);
    _watch = watcher.events.listen(
      (event) {
        if (p.split(p.relative(event.path, from: _folder)).any(isIgnoredName)) return;
        // Restarting the timer lets a file that is still being written settle down.
        _settle?.cancel();
        _settle = Timer(_settleTime, syncNow);
      },
      onError: (Object _) {
        // For example too many folders for inotify. The next round tries again.
        unawaited(_watch?.cancel());
        _watch = null;
      },
      cancelOnError: true,
    );
    // Changes in the time until then are not reported.
    unawaited(watcher.ready.then((_) => syncNow(), onError: (Object _) {}));
  }
}
