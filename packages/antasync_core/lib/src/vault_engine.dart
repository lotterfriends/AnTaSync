import 'dart:async';

import 'api.dart';
import 'config.dart';
import 'crypto.dart';
import 'engine.dart';
import 'files.dart';
import 'shared_folders.dart';

/// Keeps a vault and the shared folders in it in sync. Each of them has a [SyncEngine] of its own.
class VaultEngine {
  VaultEngine({required this._config, required this._keys, required this._store, this._onProgress})
    : _api = Api(_config.server, _config.token),
      _main = SyncEngine(config: _config, keys: _keys, statePath: _store.statePath, onProgress: _onProgress);

  /// So that a shared folder that keeps changing does not hold up the rest.
  static const _maxRounds = 20;

  final DeviceConfig _config;
  final VaultKeys _keys;
  final ConfigStore _store;
  final void Function(SyncProgress)? _onProgress;
  final Api _api;
  final SyncEngine _main;
  late final _placer = FolderPlacer(
    _store,
    _keys,
    _api,
    _config.folder,
    closeState: (id) => _shared.remove(id)?.engine.close(),
  );
  final _shared = <String, ({String path, SyncEngine engine})>{};
  final _waiting = <Api>{};
  String? _tag;
  bool _cancelled = false;

  /// The folder where so many files were missing that the user has to decide. Empty for the vault itself.
  String? _asked;

  final _complete = <String>{};

  /// Whether everything in a shared folder was on this device after the last sync.
  bool isComplete(String folderId) => _complete.contains(folderId);

  DateTime? get lastSync => _main.lastSync;

  /// See [SyncEngine.sync]. A deletion that was allowed only counts for the folder the user was asked about.
  Future<SyncReport> sync({bool allowMassDeletion = false}) async {
    bool allows(String id) => allowMassDeletion && (_asked ?? id) == id;
    MassDeletionException? massDeletion;
    String? asked;
    FoundFolders? found;
    SyncReport report;
    try {
      report = await _main.sync(
        allowMassDeletion: allows(''),
        findShared: (state) async {
          final folders = await _placer.update(state);
          found = folders;
          return folders.folders.values.map((folder) => folder.path);
        },
      );
    } on MassDeletionException catch (e) {
      (massDeletion, asked, report) = (e, '', SyncReport());
    }
    final folders = found!;
    _tag = folders.tag;
    report.issues.addAll(folders.issues);
    report.requests.addAll(folders.requests);
    _dropEngines(folders);
    _complete.clear();

    for (final MapEntry(key: id, value: keys) in folders.keys.entries) {
      if (_cancelled) throw SyncCancelledException();
      final path = folders.folders[id]!.path;
      try {
        await _syncShared(
          id,
          path,
          keys,
          report,
          converted: folders.converted.contains(id),
          allowMassDeletion: allows(id),
        );
      } on MassDeletionException catch (e) {
        if (massDeletion == null) (massDeletion, asked) = (e, id);
      } on FolderMissingException {
        report.issues.add((kind: IssueKind.sharedFolderGone, path: path, detail: ''));
      } on SyncBusyException {
        continue;
      } on ApiException catch (e) {
        // Access may have just ended. The next look at the server tells.
        if ((e.status != 403 && e.status != 404) || e is NotApprovedException) rethrow;
        report.issues.add((kind: IssueKind.sharedFolderRefused, path: path, detail: e.code));
        // Waiting for news from it would only be refused as well.
        _shared.remove(id)?.engine.close();
      }
    }
    _asked = asked;
    if (massDeletion != null) throw massDeletion;
    return report;
  }

  Future<void> _syncShared(
    String id,
    String path,
    VaultKeys keys,
    SyncReport report, {
    required bool converted,
    required bool allowMassDeletion,
  }) async {
    final onProgress = _onProgress;
    final engine = (_shared[id] ??= (
      path: path,
      engine: SyncEngine(
        config: _config,
        keys: keys,
        statePath: _store.folderStatePath(id),
        folderId: id,
        root: LocalFolder(_config.folder).absolute(path),
        onProgress: onProgress == null
            ? null
            : (progress) => onProgress((done: progress.done, total: progress.total, path: '$path/${progress.path}')),
      ),
    )).engine;
    for (var round = 1; ; round++) {
      final taken = SyncReport();
      final part = await engine.sync(allowMassDeletion: allowMassDeletion);
      report.uploaded += part.uploaded;
      report.downloaded += part.downloaded;
      report.deleted += part.deleted;
      report.conflicts.addAll(part.conflicts.map((name) => '$path/$name'));
      final moved = converted ? await _main.handOver(path, engine.livePaths, taken) : (added: 0, removed: 0);
      // What did not fit may do so, now that the same files are gone from the vault.
      final roomMade = moved.removed > 0 && part.issues.any((issue) => issue.kind == IssueKind.quota);
      if ((moved.added == 0 && !roomMade) || round == _maxRounds) {
        report.issues.addAll(taken.issues);
        if (part.issues.isEmpty && taken.issues.isEmpty) _complete.add(id);
        for (final issue in part.issues) {
          final full = issue.path.isEmpty ? path : '$path/${issue.path}';
          report.issues.add((kind: issue.kind, path: full, detail: issue.detail));
        }
        return;
      }
    }
  }

  void _dropEngines(FoundFolders found) => _shared.removeWhere((id, shared) {
    if (found.keys.containsKey(id) && found.folders[id]!.path == shared.path) return false;
    shared.engine.close();
    return true;
  });

  /// Waits up to [waitSeconds] for news from other devices, in the vault or in a shared folder. True if there are any.
  Future<bool> waitForRemoteChange(int waitSeconds) async {
    final round = <Api>[];
    Api api([String? folderId]) {
      final api = Api(_config.server, _config.token, folderId);
      round.add(api);
      return api;
    }

    final waits = [
      _main.waitForRemoteChange(waitSeconds, api(), folders: _tag),
      for (final MapEntry(key: id, value: shared) in _shared.entries)
        shared.engine.waitForRemoteChange(waitSeconds, api(id)),
    ];
    _waiting.addAll(round);
    final news = Completer<bool>();
    var left = waits.length;
    for (final wait in waits) {
      unawaited(
        wait.then(
          (changed) {
            left--;
            if (!news.isCompleted && (changed || left == 0)) news.complete(changed);
          },
          onError: (Object error, StackTrace trace) {
            if (!news.isCompleted) news.completeError(error, trace);
          },
        ),
      );
    }
    try {
      return await news.future;
    } finally {
      for (final api in round) {
        api.close();
        _waiting.remove(api);
      }
    }
  }

  /// Makes a running sync stop at the next chunk. The engine cannot be used afterwards.
  void cancel() {
    _cancelled = true;
    _main.cancel();
    _api.close();
    for (final shared in _shared.values) {
      shared.engine.cancel();
    }
    for (final api in _waiting) {
      api.close();
    }
  }

  void close() {
    cancel();
    _main.close();
    for (final shared in _shared.values) {
      shared.engine.close();
    }
  }
}
