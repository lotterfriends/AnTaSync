import 'dart:async';
import 'dart:isolate';

import 'config.dart';
import 'sync_loop.dart';
import 'vault.dart';

/// Runs a [SyncLoop] in its own isolate, so that hashing and encryption never hold up a user interface.
class SyncWorker {
  SyncWorker._(this._isolate, this._commands, this._events, this.status);

  final Isolate _isolate;
  final SendPort _commands;
  final ReceivePort _events;
  final Stream<SyncStatus> status;

  static Future<SyncWorker> start(ConfigStore store) async {
    final events = ReceivePort();
    final ready = Completer<SendPort>();
    late final StreamController<SyncStatus> status;
    status = StreamController<SyncStatus>.broadcast();
    events.listen((message) {
      switch (message) {
        case final SendPort port:
          ready.complete(port);
        case final SyncStatus update:
          status.add(update);
        case final List<Object?> error:
          // An uncaught error ends the isolate.
          final failure = StateError('${error.first}');
          if (!ready.isCompleted) ready.completeError(failure);
          status.add(SyncStatus(SyncPhase.needsAttention, problem: SyncProblem.damagedData, detail: '${error.first}'));
      }
    }, onDone: status.close);
    final isolate = await Isolate.spawn(_main, (events.sendPort, store.directory), onError: events.sendPort);
    try {
      return SyncWorker._(isolate, await ready.future, events, status.stream);
    } on Object {
      isolate.kill();
      events.close();
      rethrow;
    }
  }

  void syncNow({bool allowMassDeletion = false}) => _commands.send(allowMassDeletion);

  Future<void> stop() async {
    final stopped = ReceivePort();
    _commands.send(stopped.sendPort);
    await stopped.first.timeout(const Duration(seconds: 5), onTimeout: () => null);
    _isolate.kill();
    _events.close();
  }

  static Future<void> _main((SendPort, String) args) async {
    final (events, directory) = args;
    final vault = (await Vault.open(ConfigStore(directory)))!;
    late final SyncLoop loop;
    final engine = vault.engine(onProgress: (progress) => loop.progress(progress));
    loop = SyncLoop(engine, vault.config.folder);
    loop.status.listen(events.send);
    final commands = ReceivePort();
    commands.listen((message) async {
      if (message is bool) {
        loop.syncNow(allowMassDeletion: message);
      } else if (message is SendPort) {
        await loop.stop();
        vault.close();
        commands.close();
        message.send(null);
      }
    });
    events.send(commands.sendPort);
    await loop.run();
  }
}
