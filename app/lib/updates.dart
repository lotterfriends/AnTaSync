import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'controller.dart';
import 'installer.dart';
import 'release.dart';

enum UpdateStep { none, checking, downloading, installing }

/// Looks for a newer version in the releases on GitHub, and installs it when the user says so.
///
/// Never asks the server that the files are synced with: thanks to the encryption nobody has to trust it, but an update
/// is a program that runs with all rights of the user.
class Updates extends ChangeNotifier {
  Updates(this._controller, {Installer? installer, Future<String> Function()? installedVersion})
    : _installer = installer ?? Installer(),
      _installedVersion = installedVersion ?? (() async => (await PackageInfo.fromPlatform()).version);

  /// The app often runs for days, so it asks again from time to time.
  static const _interval = Duration(hours: 12);

  final AppController _controller;
  final Installer _installer;
  final Future<String> Function() _installedVersion;
  Timer? _timer;
  Future<bool>? _checking;

  UpdateStep step = UpdateStep.none;

  /// The version that is running. Null until [start] has found out.
  String? current;

  /// The newer version, also if it was found before the last start.
  ReleasePackage? available;

  /// How much of it is downloaded, from 0 to 1.
  double progress = 0;
  String? error;

  bool get supported => _installer.kind != null;
  PackageKind? get kind => _installer.kind;
  bool get byHand => _installer.byHand;
  bool get busy => step != UpdateStep.none;

  /// Whether the app looks for updates by itself.
  bool get automatic => _controller.setting('checkForUpdates') != false;

  set automatic(bool value) {
    _controller.saveSetting('checkForUpdates', value);
    notifyListeners();
  }

  DateTime? get lastCheck => switch (_controller.setting('lastUpdateCheck')) {
    final int time => DateTime.fromMillisecondsSinceEpoch(time),
    _ => null,
  };

  Future<void> start() async {
    final kind = _installer.kind;
    if (kind == null) return;
    current = await _installedVersion();
    final saved = _controller.setting('update');
    final found = ReleasePackage.fromJson(saved, kind);
    if (found != null && found.isNewerThan(current!)) {
      available = found;
    } else {
      // It is installed now, perhaps in another way than before, for which nobody has looked yet.
      if (saved != null) {
        _controller
          ..saveSetting('update', null)
          ..saveSetting('lastUpdateCheck', null);
      }
      await _installer.cleanUp();
    }
    notifyListeners();
    _timer = Timer(const Duration(seconds: 10), checkIfDue);
  }

  @visibleForTesting
  void checkIfDue() {
    _timer?.cancel();
    _timer = Timer(const Duration(hours: 1), checkIfDue);
    final last = lastCheck;
    // The clock may have been set back in the meantime.
    if (!automatic || busy || (last != null && DateTime.now().difference(last).abs() < _interval)) return;
    unawaited(check(silent: true));
  }

  /// Looks for a newer version. Returns whether that worked. With [silent], the user does not hear about it if not.
  Future<bool> check({bool silent = false}) async {
    if (busy || !supported) return false;
    return _checking = _check(silent);
  }

  Future<bool> _check(bool silent) async {
    _show(UpdateStep.checking);
    try {
      final version = current ??= await _installedVersion();
      final release = await _installer.fetchLatest();
      final latest = ReleasePackage.versionOf(release);
      final found = ReleasePackage.find(release, _installer.kind!);
      if (found == null && latest != null && compareVersions(latest, version) > 0) {
        // It takes a while until the packages of a new release are built. The next automatic check is in an hour.
        throw UpdateException('The download of AnTaSync $latest is not ready yet. Please try again later.');
      }
      available = found != null && found.isNewerThan(version) ? found : null;
      _controller
        ..saveSetting('lastUpdateCheck', DateTime.now().millisecondsSinceEpoch)
        ..saveSetting('update', available?.toJson());
      return true;
    } on Exception catch (e) {
      if (!silent) error = '$e';
      return false;
    } finally {
      _show(UpdateStep.none, error: error);
    }
  }

  /// Downloads the newer version and installs it. On a PC, the app then restarts.
  Future<void> install() async {
    if (available == null || step == UpdateStep.downloading || step == UpdateStep.installing) return;
    if (byHand) {
      try {
        await _installer.openInBrowser(available!);
      } on UpdateException catch (e) {
        _show(UpdateStep.none, error: e.message);
      }
      return;
    }
    // What was found earlier may have been replaced by now. If GitHub cannot say, the download will show it.
    await (step == UpdateStep.checking ? _checking : check(silent: true));
    final package = available;
    if (busy) return;
    if (package == null) return _show(UpdateStep.none, error: 'This version is not offered any more.');
    progress = 0;
    _show(UpdateStep.downloading);
    try {
      final path = await _installer.download(package, (value) {
        progress = value;
        notifyListeners();
      });
      // Elsewhere, the app only ends after the installation, and until then the user can begin another text.
      final endsNow = kind == PackageKind.apk || kind == PackageKind.windowsSetup;
      if (kind == PackageKind.apk) await _untilVisible();
      if (endsNow && !await _controller.mayQuit()) return;
      _show(UpdateStep.installing);
      await _installer.install(path);
      if (kind == PackageKind.apk) return;
      if (!endsNow && !await _controller.mayQuit()) {
        throw UpdateException('Please quit AnTaSync and start it again to finish the update.');
      }
      await _installer.restart(path);
      await _controller.quit();
    } on UpdateException catch (e) {
      error = e.message;
    } finally {
      _show(UpdateStep.none, error: error);
    }
  }

  /// Android silently ignores an app that wants to open the installer while the user is in another one.
  static Future<void> _untilVisible() async {
    bool hidden(AppLifecycleState? state) => state != null && state != AppLifecycleState.resumed;
    if (!hidden(WidgetsBinding.instance.lifecycleState)) return;
    final visible = Completer<void>();
    final listener = AppLifecycleListener(onResume: visible.complete);
    await visible.future;
    listener.dispose();
  }

  void _show(UpdateStep next, {String? error}) {
    step = next;
    this.error = error;
    notifyListeners();
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
