import 'dart:async';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import 'crypto.dart';
import 'manifest.dart';

/// The local file as it was when it last matched the server.
typedef Base = ({int rev, int size, int modifiedUs, int changedUs, String content});

/// The newest version of a file the server told us about.
typedef Remote = ({String fileId, int rev, Manifest manifest});

/// What this device remembers between syncs. Holds file names, but no file content or keys.
class SyncState {
  SyncState(String path) : _db = path.isEmpty ? sqlite3.openInMemory() : sqlite3.open(path) {
    // First of all, because another isolate or program may be closing the database, which locks it for a moment.
    _db.execute('PRAGMA busy_timeout = 5000');
    final version = _db.userVersion;
    if (version > _schemaVersion) {
      _db.close();
      throw StateError('A newer version of AnTaSync was used here before. Please update this one.');
    }
    _useWal();
    _db.execute('''
      PRAGMA synchronous = NORMAL;
      CREATE TABLE IF NOT EXISTS info (key TEXT PRIMARY KEY, value) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS remote (
        path TEXT PRIMARY KEY, file_id TEXT NOT NULL, rev INTEGER NOT NULL, manifest TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS base (
        path TEXT PRIMARY KEY, rev INTEGER NOT NULL, size INTEGER NOT NULL,
        modified_us INTEGER NOT NULL, changed_us INTEGER NOT NULL, content TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS refused (
        path TEXT PRIMARY KEY, size INTEGER NOT NULL, modified_us INTEGER NOT NULL, changed_us INTEGER NOT NULL,
        content TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS unreadable (file_id TEXT PRIMARY KEY, rev INTEGER NOT NULL) WITHOUT ROWID;
    ''');
    if (version < _schemaVersion) _db.userVersion = _schemaVersion;
  }

  /// Readers and the sync do not lock each other out. While the database changes to this mode, SQLite does not wait for
  /// others, whatever the timeout says.
  void _useWal() {
    for (var left = 100; ; left--) {
      try {
        _db.execute('PRAGMA journal_mode = WAL');
        return;
      } on SqliteException catch (e) {
        if (e.resultCode != SqlError.SQLITE_BUSY || left == 0) rethrow;
        sleep(const Duration(milliseconds: 20));
      }
    }
  }

  /// Raise it with every change of the tables, and add the step from the version before to the constructor.
  static const _schemaVersion = 2;

  final Database _db;

  void close() => _db.close();

  T transaction<T>(T Function() body) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      final result = body();
      _db.execute('COMMIT');
      return result;
    } on Object {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  Object? _info(String key) {
    final rows = _db.select('SELECT value FROM info WHERE key = ?', [key]);
    return rows.isEmpty ? null : rows.first['value'];
  }

  void _setInfo(String key, Object value) =>
      _db.execute('INSERT INTO info VALUES (?, ?) ON CONFLICT DO UPDATE SET value = excluded.value', [key, value]);

  int get cursor => _info('cursor') as int? ?? 0;

  /// Which history of the server the cursor belongs to. Null if the server did not say so yet.
  String? get epoch => _info('epoch') as String?;

  void setCursor(int cursor, String? epoch) {
    _setInfo('cursor', cursor);
    if (epoch != null) _setInfo('epoch', epoch);
  }

  DateTime? get lastSync {
    final ms = _info('last_sync') as int?;
    return ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  set lastSync(DateTime? value) => _setInfo('last_sync', value!.millisecondsSinceEpoch);

  Map<String, Remote> remotes() => {
    for (final row in _db.select('SELECT * FROM remote'))
      row['path'] as String: (
        fileId: row['file_id'] as String,
        rev: row['rev'] as int,
        manifest: Manifest.fromJson(row['manifest'] as String),
      ),
  };

  Remote? remote(String path) {
    final rows = _db.select('SELECT * FROM remote WHERE path = ?', [path]);
    if (rows.isEmpty) return null;
    return (
      fileId: rows.first['file_id'] as String,
      rev: rows.first['rev'] as int,
      manifest: Manifest.fromJson(rows.first['manifest'] as String),
    );
  }

  bool isLive(String path) => !(remote(path)?.manifest.deleted ?? true);

  void setRemote(Remote remote) {
    _db.execute(
      'INSERT INTO remote VALUES (?, ?, ?, ?) ON CONFLICT DO UPDATE SET '
      'file_id = excluded.file_id, rev = excluded.rev, manifest = excluded.manifest',
      [remote.manifest.path, remote.fileId, remote.rev, remote.manifest.toJson()],
    );
    removeUnreadable(remote.fileId);
  }

  /// Files whose current version on the server makes no sense to this device, with the revision.
  Map<String, int> unreadable() => {
    for (final row in _db.select('SELECT * FROM unreadable')) row['file_id'] as String: row['rev'] as int,
  };

  void setUnreadable(String fileId, int rev) =>
      _db.execute('INSERT OR REPLACE INTO unreadable VALUES (?, ?)', [fileId, rev]);

  void removeUnreadable(String fileId) => _db.execute('DELETE FROM unreadable WHERE file_id = ?', [fileId]);

  Map<String, Base> bases() => basesBelow('');

  /// [prefix] is empty, or a folder with a `/` at the end. In byte order, `0` follows `/`.
  ResultSet _below(String columns, String prefix, String condition) => prefix.isEmpty
      ? _db.select('SELECT $columns WHERE $condition')
      : _db.select('SELECT $columns WHERE $condition AND path > ? AND path < ?', [
          prefix,
          '${prefix.substring(0, prefix.length - 1)}0',
        ]);

  /// Paths below [prefix] that exist on the server.
  List<String> livePathsBelow(String prefix) => [
    for (final row in _below('path FROM remote', prefix, "manifest ->> 'deleted' IS NULL")) row['path'] as String,
  ];

  /// The files below [prefix] that exist on the server.
  Map<String, Manifest> liveBelow(String prefix) => {
    for (final row in _below('path, manifest FROM remote', prefix, "manifest ->> 'deleted' IS NULL"))
      row['path'] as String: Manifest.fromJson(row['manifest'] as String),
  };

  Map<String, Base> basesBelow(String prefix) => {
    for (final row in _below('* FROM base', prefix, 'TRUE'))
      row['path'] as String: (
        rev: row['rev'] as int,
        size: row['size'] as int,
        modifiedUs: row['modified_us'] as int,
        changedUs: row['changed_us'] as int,
        content: row['content'] as String,
      ),
  };

  void setBase(String path, Base base) => _db.execute('INSERT OR REPLACE INTO base VALUES (?, ?, ?, ?, ?, ?)', [
    path,
    base.rev,
    base.size,
    base.modifiedUs,
    base.changedUs,
    base.content,
  ]);

  void removeBase(String path) => _db.execute('DELETE FROM base WHERE path = ?', [path]);

  /// The content of a file that did not fit into the vault, if it still looks the same. Saves reading it all again.
  String? refused(String path, {required int size, required int modifiedUs, required int changedUs}) {
    final rows = _db.select(
      'SELECT content FROM refused WHERE path = ? AND size = ? AND modified_us = ? AND changed_us = ?',
      [path, size, modifiedUs, changedUs],
    );
    return rows.isEmpty ? null : rows.first['content'] as String;
  }

  void setRefused(String path, String content, {required int size, required int modifiedUs, required int changedUs}) =>
      _db.execute('INSERT OR REPLACE INTO refused VALUES (?, ?, ?, ?, ?)', [
        path,
        size,
        modifiedUs,
        changedUs,
        content,
      ]);

  /// Forgets the refused files that are not in [paths].
  void keepRefused(Set<String> paths) => transaction(() {
    for (final row in _db.select('SELECT path FROM refused')) {
      if (!paths.contains(row['path'])) _db.execute('DELETE FROM refused WHERE path = ?', [row['path']]);
    }
  });

  void reset() => _db.execute(
    'DELETE FROM base; DELETE FROM remote; DELETE FROM refused; DELETE FROM unreadable; '
    "DELETE FROM info WHERE key IN ('cursor', 'epoch', 'last_sync');",
  );

  // --- Lease --------------------------------------------------------------------------------

  static const _leaseTime = Duration(seconds: 45);

  /// Makes sure only one process or isolate syncs at a time. The lease runs out on its own if
  /// its holder is killed. Returns null if another holder is active.
  Lease? acquireLease() {
    final owner = encodeBase64Url(randomBytes(12));
    final acquired = transaction(() {
      final until = _info('lease_until') as int? ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      // An end far in the future means the clock was set back.
      if (until > now && until - now <= _leaseTime.inMilliseconds) return false;
      _setInfo('lease_owner', owner);
      _extendLease();
      return true;
    });
    return acquired ? Lease._(this, owner) : null;
  }

  void _extendLease() => _setInfo('lease_until', DateTime.now().add(_leaseTime).millisecondsSinceEpoch);
}

class Lease {
  Lease._(this._state, this._owner) {
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _ifHeld(_state._extendLease));
  }

  final SyncState _state;
  final String _owner;
  late final Timer _timer;

  void _ifHeld(void Function() action) => _state.transaction(() {
    if (_state._info('lease_owner') == _owner) action();
  });

  void release() {
    _timer.cancel();
    _ifHeld(() => _state._setInfo('lease_until', 0));
  }
}
