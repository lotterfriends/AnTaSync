import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/widgets.dart';
import 'package:workmanager/workmanager.dart';

import 'controller.dart';

/// Android wakes the app about every 15 minutes, the shortest interval it allows.
const _interval = Duration(minutes: 15);
const _periodic = 'periodic-sync';
const _immediate = 'immediate-sync';

/// Runs in a process of its own making, without any user interface.
@pragma('vm:entry-point')
void backgroundMain() {
  Workmanager().executeTask((_, _) async {
    WidgetsFlutterBinding.ensureInitialized();
    final vault = await Vault.open(await openConfigStore());
    if (vault == null) return true;
    final engine = vault.engine();
    try {
      await engine.sync();
      return true;
    } on OfflineException {
      // Ask for another try soon. Everything that was already transferred stays.
      return false;
    } on Exception {
      // Needs the user, who sees the reason when opening the app.
      return true;
    } finally {
      engine.close();
      vault.close();
    }
  });
}

Constraints _constraints(bool wifiOnly) =>
    Constraints(networkType: wifiOnly ? NetworkType.unmetered : NetworkType.connected, requiresBatteryNotLow: true);

Future<void> initBackgroundSync() async {
  if (Platform.isAndroid) await Workmanager().initialize(backgroundMain);
}

Future<void> scheduleBackgroundSync(bool wifiOnly) async {
  if (!Platform.isAndroid) return;
  await Workmanager().registerPeriodicTask(
    _periodic,
    _periodic,
    frequency: _interval,
    constraints: _constraints(wifiOnly),
    existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
  );
}

/// Finishes what was under way when the app went out of sight.
Future<void> scheduleImmediateSync(bool wifiOnly) async {
  if (!Platform.isAndroid) return;
  await Workmanager().registerOneOffTask(
    _immediate,
    _immediate,
    constraints: _constraints(wifiOnly),
    existingWorkPolicy: ExistingWorkPolicy.replace,
  );
}

Future<void> cancelBackgroundSync() async {
  if (Platform.isAndroid) await Workmanager().cancelAll();
}
