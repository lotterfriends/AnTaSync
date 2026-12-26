import 'dart:async';

import 'package:antasync_core/antasync_core.dart';
import 'package:test/test.dart';

import 'support.dart';

Future<void> eventually(bool Function() check, {int seconds = 20}) async {
  final end = DateTime.now().add(Duration(seconds: seconds));
  while (!check()) {
    if (DateTime.now().isAfter(end)) fail('Did not happen within $seconds seconds.');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  test('two running devices follow each other live and survive a server outage', () async {
    final server = await TestServer.start();
    addTearDown(() async {
      await server.stop();
      server.dataDir.deleteSync(recursive: true);
    });
    final a = await TestDevice.first(server, 'PC');
    final b = await a.pair('Handy');
    final workerA = await SyncWorker.start(a.store);
    final workerB = await SyncWorker.start(b.store);
    SyncStatus? last;
    workerA.status.listen((s) => last = s);

    a.write('neu.txt', 'hallo');
    await eventually(() => b.contents['neu.txt'] == 'hallo');
    b.write('Ordner/antwort.txt', 'auch hallo');
    await eventually(() => a.contents['Ordner/antwort.txt'] == 'auch hallo');

    await server.stop();
    a.write('offline.txt', 'x');
    await eventually(() => last?.phase == SyncPhase.offline);
    await server.restart();
    await eventually(() => b.contents['offline.txt'] == 'x', seconds: 40);

    await eventually(() => last?.phase == SyncPhase.idle);
    var updates = 0;
    workerA.status.listen((_) => updates++);
    await Future<void>.delayed(const Duration(seconds: 5));
    expect(updates, lessThan(6), reason: 'must come to rest');

    await workerA.stop();
    await workerB.stop();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
