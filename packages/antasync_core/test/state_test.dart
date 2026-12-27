import 'dart:io';
import 'dart:isolate';

import 'package:antasync_core/src/state.dart';
import 'package:test/test.dart';

void main() {
  test('the app can read the state while the sync opens and closes it', () async {
    final dir = Directory.systemTemp.createTempSync('antasync-state-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/state.db';
    void openOften() {
      for (var i = 0; i < 300; i++) {
        SyncState(path)
          ..setCursor(i, null)
          ..close();
      }
    }

    await Future.wait([Isolate.run(openOften), Isolate.run(openOften)]);
    final state = SyncState(path);
    expect(state.cursor, 299);
    state.close();
  });
}
