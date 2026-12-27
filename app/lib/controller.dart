import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'autostart.dart';
import 'background.dart';
import 'desktop.dart';
import 'updates.dart';

Future<ConfigStore> openConfigStore() async => Platform.isAndroid
    ? ConfigStore(p.join((await getApplicationSupportDirectory()).path, 'antasync'))
    : ConfigStore.forDesktop();

enum FileOrder {
  name('Name'),
  changed('Last change'),
  size('Size');

  const FileOrder(this.label);
  final String label;
}

/// Holds the vault and the running sync for the user interface.
class AppController extends ChangeNotifier with WidgetsBindingObserver {
  AppController(this.store);

  final ConfigStore store;
  late final updates = Updates(this);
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

  /// Runs [action] without a worker. Nothing can start one in the meantime.
  Future<void> _paused(FutureOr<void> Function() action) => _enqueue(() async {
    try {
      await _stopNow();
      await action();
    } finally {
      await _startNow();
    }
  });

  /// Does not throw: if the sync cannot start, that is its status.
  Future<void> _start() => _enqueue(_startNow);

  Future<void> _startNow() async {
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
  }

  Future<void> _stop() => _enqueue(_stopNow);

  Future<void> _stopNow() async {
    final worker = _worker;
    _worker = null;
    await worker?.stop();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // On Android the system may freeze the app at any time once it is out of sight. WorkManager
    // takes over then. On a PC syncing goes on without a window.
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
      // It could not start the last time, or something else comes first.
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
  Future<void> compareAgain() => _paused(() => vault!.resetState());

  /// Syncs another folder from now on. See [Vault.changeFolder].
  Future<void> changeFolder(String folder, {required bool move}) => _paused(() {
    vault = vault!.changeFolder(folder, move: move);
    status = const SyncStatus(SyncPhase.starting);
    notifyListeners();
  });

  /// Leaves a shared folder, or ends the sharing. See [Vault.leaveFolder].
  Future<void> leaveFolder(String id, {bool force = false}) async {
    if (!leaving.add(id)) return;
    notifyListeners();
    try {
      await _paused(() => vault!.leaveFolder(id, force: force));
    } finally {
      leaving.remove(id);
      notifyListeners();
    }
  }

  /// The shared folders that are synced a last time before they are left.
  final leaving = <String>{};

  /// Downloads a shared folder again that was deleted on this device.
  Future<void> restoreFolder(String id) => _paused(() => vault!.sharing.restoreHere(id));

  /// Signs this device off. With [force], also if the server cannot be told.
  Future<void> leave({bool force = false}) => _end((vault) async => force ? vault.forget() : await vault.leave());

  /// Erases everything on the server. See [Vault.deleteFromServer].
  Future<void> deleteServerData() => _end((vault) => vault.deleteFromServer());

  Future<void> _end(Future<void> Function(Vault) action) async {
    await _paused(() async {
      await action(vault!);
      vault = null;
    });
    await cancelBackgroundSync();
    if (isDesktop) autostart = false;
    notifyListeners();
  }

  /// Asks about a text that is not saved yet. Returns false if the app has to stay. Null if there is none.
  Future<bool> Function()? confirmQuit;

  /// Whether the app may end now. Asks the user if a text is not saved yet.
  Future<bool> mayQuit() async {
    final confirm = confirmQuit;
    if (confirm == null) return true;
    if (isDesktop) await TrayIcon.showWindow();
    return confirm();
  }

  Future<void> quit() async {
    await _stop();
    if (Platform.isWindows) await TrayIcon.remove();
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

  Object? setting(String key) => _settings[key];

  /// Like the other settings, but without telling the listeners.
  void saveSetting(String key, Object? value) {
    _settings[key] = value;
    _settingsFile
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(_settings));
  }

  void _set(String key, Object value) {
    saveSetting(key, value);
    notifyListeners();
  }

  bool get wifiOnly => _settings['wifiOnly'] != false;

  set wifiOnly(bool value) {
    _set('wifiOnly', value);
    unawaited(scheduleBackgroundSync(value));
  }

  /// How others see this user in shared folders.
  String get myName => _settings['myName'] as String? ?? '';

  set myName(String value) => _set('myName', value);

  /// Light, dark, or whatever the system uses.
  ThemeMode get themeMode => ThemeMode.values.asNameMap()[_settings['theme']] ?? ThemeMode.system;

  set themeMode(ThemeMode value) => _set('theme', value.name);

  /// On a PC only.
  TrayIconStyle get trayIconStyle => TrayIconStyle.values.asNameMap()[_settings['trayIcon']] ?? TrayIconStyle.color;

  set trayIconStyle(TrayIconStyle value) => _set('trayIcon', value.name);

  FileOrder get fileOrder => FileOrder.values.asNameMap()[_settings['fileOrder']] ?? FileOrder.name;

  bool get fileOrderReversed => _settings['fileOrderReversed'] == true;

  void setFileOrder(FileOrder order, {required bool reversed}) {
    _settings['fileOrder'] = order.name;
    _set('fileOrderReversed', reversed);
  }

  /// Whether the files are shown as a grid instead of a list.
  bool get showsGrid => _settings['grid'] == true;

  set showsGrid(bool value) => _set('grid', value);

  /// Whether AnTaSync starts with the desktop session, without a window. On a PC only.
  bool get autostart => autostartEnabled;

  set autostart(bool value) {
    autostartEnabled = value;
    notifyListeners();
  }
}
