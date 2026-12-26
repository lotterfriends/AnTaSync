import 'dart:io';
import 'dart:typed_data';

import 'package:antasync/controller.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a sync that could not start is reported, and starts when asked again', () async {
    final home = Directory.systemTemp.createTempSync('antasync-controller-');
    addTearDown(() => home.deleteSync(recursive: true));
    final folder = Directory('${home.path}/files')..createSync();
    final store = ConfigStore('${home.path}/config')
      ..save(
        DeviceConfig(
          // Nobody listens there.
          server: Uri.parse('http://127.0.0.1:9'),
          masterKey: Uint8List(32),
          deviceId: 'device',
          token: 'token',
          deviceName: 'PC',
          folder: folder.path,
        ),
      );
    final vault = (await Vault.open(store))!;
    final config = File('${home.path}/config/config.json');
    final content = config.readAsStringSync();
    config.writeAsStringSync('damaged');

    final controller = AppController(store);
    await controller.adopt(vault);
    expect(controller.status.phase, SyncPhase.needsAttention);

    config.writeAsStringSync(content);
    controller.syncNow();
    final end = DateTime.now().add(const Duration(seconds: 20));
    while (controller.status.phase != SyncPhase.offline && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(controller.status.phase, SyncPhase.offline);

    // While the device signs off, nothing can start the sync again.
    final leaving = controller.leave(force: true);
    controller.syncNow();
    await Future<void>.delayed(Duration.zero);
    controller.syncNow();
    await leaving;
    final last = controller.status;
    controller.syncNow();
    await Future<void>.delayed(const Duration(seconds: 1));
    expect(controller.vault, isNull);
    expect(controller.status, same(last));
  });
}
