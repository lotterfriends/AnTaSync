import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;

const _usage = '''
AnTaSync: Ende-zu-Ende-verschlüsselte Dateisynchronisation

  antasync create --server URL --folder ORDNER   Neuen Tresor anlegen (fragt nach dem Einrichtungstoken)
  antasync join --folder ORDNER                  Mit einem Tresor verbinden (fragt nach dem Kopplungscode)
  antasync recover --server URL --folder ORDNER  Mit dem Wiederherstellungsschlüssel verbinden
  antasync run                                   Laufend synchronisieren, bis Strg+C
  antasync sync                                  Einmal synchronisieren
  antasync pair                                  Weiteres Gerät koppeln (zeigt einen QR-Code)
  antasync devices                               Geräte auflisten
  antasync remove GERÄTE-ID                      Gerät aussperren
  antasync history PFAD                          Versionen einer Datei anzeigen
  antasync restore PFAD REVISION                 Alte Version zurückholen
  antasync recovery-key                          Wiederherstellungsschlüssel anzeigen
  antasync reset                                 Beim nächsten Mal alles neu vergleichen (löscht nichts)
  antasync leave                                 Gerät abmelden (die Dateien bleiben)

Optionen:
''';

class _UserError implements Exception {
  _UserError(this.message);
  final String message;
}

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('server', help: 'Adresse des Servers, zum Beispiel https://sync.example.org')
    ..addOption('folder', help: 'Ordner, der synchronisiert wird')
    ..addOption('name', help: 'Name dieses Geräts', defaultsTo: Platform.localHostname)
    ..addFlag('allow-http', negatable: false, help: 'Verbindung ohne TLS zulassen')
    ..addFlag('allow-mass-deletion', negatable: false, help: 'Auch dann löschen, wenn sehr viele Dateien fehlen')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'Diese Hilfe');
  try {
    final args = parser.parse(arguments);
    if (args.flag('help') || args.rest.isEmpty) {
      stdout.write('$_usage${parser.usage}\n');
      return;
    }
    await _run(args);
    // Open connections would keep the process alive.
    exit(exitCode);
  } on _UserError catch (e) {
    _fail(e.message);
  } on FormatException catch (e) {
    _fail('Ungültige Eingabe: ${e.message}');
  } on OfflineException catch (e) {
    _fail('Der Server ist nicht erreichbar (${e.cause}).');
  } on Exception catch (e) {
    final status = statusForError(e, null);
    _fail(status == null ? '$e' : _describe(status));
  }
}

Never _fail(String message) {
  stderr.writeln(message);
  exit(1);
}

Future<void> _run(ArgResults args) async {
  final store = ConfigStore.forDesktop();
  final [command, ...rest] = args.rest;

  if (command case 'create' || 'join' || 'recover') return _setUp(command, args, store);

  final vault = await Vault.open(store);
  if (vault == null) throw _UserError('Noch nicht eingerichtet. Beginne mit "antasync create" oder "antasync join".');
  switch (command) {
    case 'run':
      await _loop(vault, store);
    case 'sync':
      await _syncOnce(vault, args.flag('allow-mass-deletion'));
    case 'pair':
      final pairing = await vault.createPairingCode();
      final code = pairing.code.encode();
      _printQr(code);
      stdout.writeln('$code\n\nGültig bis ${_time(pairing.expiresAt)} und nur für ein Gerät.');
      stdout.writeln('Der Code enthält den Schlüssel zu deinen Dateien. Gib ihn nicht weiter.');
    case 'devices':
      for (final d in await vault.devices()) {
        stdout.writeln('${d.id}  ${d.name}${d.isThis ? ' (dieses Gerät)' : ''}, zuletzt ${_time(d.lastSeen)}');
      }
    case 'remove':
      await vault.removeDevice(_argument(rest, 0, 'Geräte-ID'));
      stdout.writeln('Das Gerät hat keinen Zugriff mehr. Bereits geladene Dateien behält es.');
    case 'history':
      for (final v in await vault.history(_argument(rest, 0, 'Pfad'))) {
        final what = v.manifest.deleted ? 'gelöscht' : '${v.manifest.size} Byte';
        stdout.writeln('${'${v.rev}'.padLeft(5)}  ${_time(v.createdAt)}  $what, von ${v.manifest.device}');
      }
    case 'restore':
      final path = _argument(rest, 0, 'Pfad');
      final rev = int.parse(_argument(rest, 1, 'Revision'));
      final version = (await vault.history(path)).where((v) => v.rev == rev && !v.manifest.deleted).firstOrNull;
      if (version == null) throw _UserError('Diese Version gibt es nicht (mehr).');
      await vault.restore(version);
      stdout.writeln('Zurückgeholt. Der nächste Abgleich verteilt sie auf die anderen Geräte.');
    case 'recovery-key':
      stdout.writeln(await vault.keys.recoveryKey());
    case 'reset':
      vault.resetState();
      stdout.writeln('Der nächste Abgleich vergleicht alles neu.');
    case 'leave':
      await vault.leave();
      stdout.writeln('Abgemeldet. Die Dateien in ${vault.config.folder} sind noch da.');
    default:
      throw _UserError('Unbekannter Befehl: $command. Hilfe mit "antasync --help".');
  }
}

String _argument(List<String> rest, int index, String name) =>
    index < rest.length ? rest[index] : throw _UserError('Es fehlt: $name');

Future<void> _setUp(String command, ArgResults args, ConfigStore store) async {
  if (store.load() != null) throw _UserError('Dieses Gerät ist schon eingerichtet. Abmelden mit "antasync leave".');
  final folder = args.option('folder') ?? (throw _UserError('Es fehlt: --folder'));
  final name = args.option('name')!;

  Uri server() => checkServerUrl(args.option('server') ?? (throw _UserError('Es fehlt: --server')));
  void checkTls(Uri server) {
    if (isPlainHttp(server) && !args.flag('allow-http')) {
      throw _UserError(
        'Die Verbindung zu $server ist nicht mit TLS geschützt. Die Dateien blieben verschlüsselt, aber andere im '
        'Netz könnten das Zugriffstoken mitlesen. Wenn du das willst, ergänze --allow-http.',
      );
    }
  }

  // Secrets are asked for, not taken as options: those would show up in the shell history.
  switch (command) {
    case 'create':
      final url = server();
      checkTls(url);
      final vault = await Vault.create(
        store,
        server: url,
        setupToken: _ask('Einrichtungstoken des Servers'),
        deviceName: name,
        folder: folder,
      );
      stdout.writeln(
        '\nDein Wiederherstellungsschlüssel:\n\n  ${await vault.keys.recoveryKey()}\n\n'
        'Bewahre ihn sicher auf, zum Beispiel im Passwortmanager. Ohne ihn und ohne ein verbundenes Gerät sind '
        'die Dateien auf dem Server verloren.\n\nWeiter mit "antasync run" und "antasync pair".',
      );
    case 'join':
      final code = PairingCode.decode(_ask('Kopplungscode'));
      checkTls(code.server);
      await Vault.join(store, code: code, deviceName: name, folder: folder);
      stdout.writeln('Verbunden mit ${code.server}. Weiter mit "antasync run".');
    case 'recover':
      final url = server();
      checkTls(url);
      final key = await decodeRecoveryKey(_ask('Wiederherstellungsschlüssel'));
      final invite = _ask('Einladung (auf dem Server: node antasync-server.cjs invite)').trim();
      await Vault.join(
        store,
        code: PairingCode(server: url, masterKey: key, invite: invite),
        deviceName: name,
        folder: folder,
      );
      stdout.writeln('Verbunden mit $url. Weiter mit "antasync run".');
  }
}

String _ask(String what) {
  final terminal = stdin.hasTerminal;
  if (terminal) {
    stdout.write('$what: ');
    stdin.echoMode = false;
  }
  try {
    return stdin.readLineSync(encoding: utf8) ?? '';
  } finally {
    if (terminal) {
      stdin.echoMode = true;
      stdout.writeln();
    }
  }
}

Future<void> _syncOnce(Vault vault, bool allowMassDeletion) async {
  final engine = vault.engine();
  try {
    final r = await engine.sync(allowMassDeletion: allowMassDeletion);
    stdout.writeln('${r.uploaded} hochgeladen, ${r.downloaded} heruntergeladen, ${r.deleted} gelöscht.');
    for (final path in r.conflicts) {
      stdout.writeln('Konflikt, beide Versionen behalten: $path');
    }
    r.issues.forEach(_printIssue);
    if (r.issues.isNotEmpty) exitCode = 2;
  } finally {
    engine.close();
  }
}

Future<void> _loop(Vault vault, ConfigStore store) async {
  stdout.writeln('Synchronisiere ${vault.config.folder}. Beenden mit Strg+C.');
  final worker = await SyncWorker.start(store);
  String? last;
  worker.status.listen((status) {
    if (status.phase == SyncPhase.syncing || status.phase == SyncPhase.starting) return;
    final text = _describe(status);
    if (text != last) stdout.writeln('${_time(DateTime.now())}  $text');
    if (text != last) status.issues.forEach(_printIssue);
    last = text;
  });
  final stop = Completer<void>();
  void onSignal(ProcessSignal _) => stop.isCompleted ? null : stop.complete();
  ProcessSignal.sigint.watch().listen(onSignal);
  if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(onSignal);
  await stop.future;
  await worker.stop();
}

void _printIssue(SyncIssue issue) {
  final what = switch (issue.kind) {
    IssueKind.unreadable => 'Ordner nicht lesbar',
    IssueKind.badName => 'Name nicht unterstützt',
    IssueKind.caseCollision => 'Name unterscheidet sich nur in Groß- und Kleinschreibung',
    IssueKind.fileError => 'Fehler (${issue.detail})',
    IssueKind.damaged => 'Daten auf dem Server beschädigt oder verändert',
  };
  stderr.writeln('$what: ${issue.path.isEmpty ? p.current : issue.path}');
}

String _describe(SyncStatus status) => switch (status.problem) {
  null => switch (status.phase) {
    SyncPhase.offline => 'Der Server ist nicht erreichbar.',
    SyncPhase.busy => 'AnTaSync gleicht diesen Ordner gerade schon ab.',
    _ =>
      status.issues.isEmpty
          ? 'Alles ist aktuell.'
          : 'Abgeglichen, ${status.issues.length} Dateien brauchen Aufmerksamkeit.',
  },
  SyncProblem.signedOut => 'Dieses Gerät hat keinen Zugriff mehr auf den Tresor, oder das Token ist falsch.',
  SyncProblem.folderMissing => 'Der Ordner ist nicht da. Ist das Laufwerk eingehängt?',
  SyncProblem.massDeletion =>
    'Es fehlen auffällig viele Dateien (${status.detail}). Nichts wurde gelöscht. Wenn das so gewollt ist: '
        '"antasync sync --allow-mass-deletion". Wenn nicht: "antasync reset" holt sie zurück.',
  SyncProblem.serverRollback =>
    'Der Server hat einen älteren Stand als früher, etwa nach einem Backup. "antasync reset" vergleicht alles neu.',
  SyncProblem.damagedData => 'Unerwartete Daten vom Server: ${status.detail}',
  SyncProblem.serverError => switch (status.detail) {
    '403 invalid-invite' => 'Die Einladung ist abgelaufen, schon benutzt oder gehört zu einem anderen Tresor.',
    '200 not-antasync' => 'Unter dieser Adresse läuft kein AnTaSync-Server.',
    '507 storage-full' => 'Der Speicher des Servers ist voll.',
    _ => 'Der Server meldet einen Fehler: ${status.detail}',
  },
};

String _time(DateTime time) => time.toLocal().toString().substring(0, 19);

/// Two rows of modules per line, dark on light whatever the terminal's colours are.
void _printQr(String text) {
  final modules = qrModules(text);
  final n = modules.length;
  bool dark(int row, int column) => row >= 0 && row < n && column >= 0 && column < n && modules[row][column];
  for (var row = -2; row < n + 2; row += 2) {
    final line = StringBuffer('\x1b[30;107m');
    for (var column = -2; column < n + 2; column++) {
      line.write(switch ((dark(row, column), dark(row + 1, column))) {
        (true, true) => '█',
        (true, false) => '▀',
        (false, true) => '▄',
        _ => ' ',
      });
    }
    stdout.writeln('$line\x1b[0m');
  }
}
