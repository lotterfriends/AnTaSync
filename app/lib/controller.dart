import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'background.dart';

Future<ConfigStore> openConfigStore() async => Platform.isAndroid
    ? ConfigStore(p.join((await getApplicationSupportDirectory()).path, 'antasync'))
    : ConfigStore.forDesktop();

/// Holds the vault and the running sync for the user interface.
class AppController extends ChangeNotifier with WidgetsBindingObserver {
  AppController(this.store);

  final ConfigStore store;
  Vault? vault;
  SyncStatus status = const SyncStatus(SyncPhase.starting);
  SyncWorker? _worker;

  /// Starting and stopping the worker must not overlap.
  Future<void> _queue = Future.value();

  Future<void> init() async {
    WidgetsBinding.instance.addObserver(this);
    vault = await Vault.open(store);
    if (vault != null) unawaited(_start());
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final result = _queue.then((_) => action());
    // Whoever waits for the result gets the error. The next one in line starts anyway.
    _queue = result.catchError((Object _) {});
    return result;
  }

  /// Does not throw: if the sync cannot start, that is its status.
  Future<void> _start() => _enqueue(() async {
    if (_worker != null || vault == null) return;
    final SyncWorker worker;
    try {
      worker = _worker = await SyncWorker.start(store);
    } on Object catch (error) {
      status = SyncStatus(SyncPhase.needsAttention, problem: SyncProblem.damagedData, detail: '$error');
      notifyListeners();
      return;
    }
    worker.status.listen((update) {
      if (_worker != worker) return;
      status = update;
      notifyListeners();
    });
  });

  Future<void> _stop() => _enqueue(() async {
    final worker = _worker;
    _worker = null;
    await worker?.stop();
  });

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // On Android the system may freeze the app at any time once it is out of sight. WorkManager
    // takes over then. On Linux syncing goes on without a window.
    if (!Platform.isAndroid || vault == null) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(_start());
    } else if (state == AppLifecycleState.paused) {
      unawaited(_stop().then((_) => scheduleImmediateSync(wifiOnly)));
    }
  }

  void syncNow({bool allowMassDeletion = false}) {
    final worker = _worker;
    if (worker == null) {
      // It could not start the last time.
      unawaited(_start());
    } else {
      worker.syncNow(allowMassDeletion: allowMassDeletion);
    }
  }

  /// Takes over a vault that was just created or joined.
  Future<void> adopt(Vault newVault) async {
    vault = newVault;
    status = const SyncStatus(SyncPhase.starting);
    notifyListeners();
    await scheduleBackgroundSync(wifiOnly);
    await _start();
  }

  /// Compares everything anew. Files missing here come back from the server.
  Future<void> compareAgain() async {
    await _stop();
    vault!.resetState();
    await _start();
  }

  /// Syncs another folder from now on. See [Vault.changeFolder].
  Future<void> changeFolder(String folder, {required bool move}) async {
    await _stop();
    try {
      vault = vault!.changeFolder(folder, move: move);
      status = const SyncStatus(SyncPhase.starting);
      notifyListeners();
    } finally {
      await _start();
    }
  }

  /// Signs this device off. With [force], also if the server cannot be told.
  Future<void> leave({bool force = false}) => _end((vault) async => force ? vault.forget() : await vault.leave());

  /// Erases everything on the server. See [Vault.deleteFromServer].
  Future<void> deleteServerData() => _end((vault) => vault.deleteFromServer());

  Future<void> _end(Future<void> Function(Vault) action) async {
    final leaving = vault!;
    await _stop();
    try {
      await action(leaving);
    } on Object {
      await _start();
      rethrow;
    }
    vault = null;
    await cancelBackgroundSync();
    if (Platform.isLinux) autostart = false;
    notifyListeners();
  }

  Future<void> quit() async {
    await _stop();
    exit(0);
  }

  // --- Settings -----------------------------------------------------------------------------

  File get _settingsFile => File(p.join(store.directory, 'settings.json'));

  late final Map<String, Object?> _settings = _loadSettings();

  Map<String, Object?> _loadSettings() {
    try {
      return jsonDecode(_settingsFile.readAsStringSync()) as Map<String, Object?>;
    } on Object {
      return {};
    }
  }

  void _set(String key, Object value) {
    _settings[key] = value;
    _settingsFile
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(_settings));
    notifyListeners();
  }

  bool get wifiOnly => _settings['wifiOnly'] != false;

  set wifiOnly(bool value) {
    _set('wifiOnly', value);
    unawaited(scheduleBackgroundSync(value));
  }

  /// Light, dark, or whatever the system uses.
  ThemeMode get themeMode => ThemeMode.values.asNameMap()[_settings['theme']] ?? ThemeMode.system;

  set themeMode(ThemeMode value) => _set('theme', value.name);

  File get _autostartFile {
    final env = Platform.environment;
    final config = env['XDG_CONFIG_HOME'] ?? p.join(env['HOME']!, '.config');
    return File(p.join(config, 'autostart', 'io.github.lotterfriends.antasync.desktop'));
  }

  /// Whether AnTaSync starts with the desktop session, without a window. Linux only.
  bool get autostart => _autostartFile.existsSync();

  set autostart(bool value) {
    if (value) {
      // Quoting rules of the Desktop Entry Specification.
      final program = Platform.resolvedExecutable
          .replaceAllMapped(RegExp(r'[\\"`$]'), (m) => '\\${m[0]}')
          .replaceAll(r'\', r'\\')
          .replaceAll('%', '%%');
      _autostartFile
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          '[Desktop Entry]\nType=Application\nName=AnTaSync\nExec="$program" --background\nX-GNOME-Autostart-enabled=true\n',
        );
    } else if (_autostartFile.existsSync()) {
      _autostartFile.deleteSync();
    }
    notifyListeners();
  }
}
