import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:args/args.dart';
import 'package:path/path.dart' as p;

const _usage = '''
AnTaSync: end-to-end encrypted file sync

  antasync create --server URL --folder FOLDER   Create a new vault (asks for the setup token
                                                 or the code of an invitation)
  antasync join --folder FOLDER                  Join a vault (asks for the pairing code)
  antasync recover --server URL --folder FOLDER  Join a vault with the recovery key
  antasync run                                   Keep syncing until Ctrl+C
  antasync sync                                  Sync once
  antasync pair                                  Pair another device (shows a QR code)
  antasync devices                               List the devices
  antasync remove DEVICE-ID                      Lock a device out
  antasync history PATH                          Show the versions of a file
  antasync restore PATH REVISION                 Bring back an old version
  antasync versioning PATH on|off                Keep older versions of a file or not, for all devices
  antasync share PATH [--days N]                 Create a link to download a file or folder as it is now
  antasync links                                 List the links that work
  antasync unshare LINK                          Make a link stop working
  antasync folder FOLDER [--move]                Sync another folder (and move the files there)
  antasync storage                               Show how much room is taken up on the server
  antasync delete-old-versions                   Make room: delete all older versions and deleted files
  antasync recovery-key                          Show the recovery key
  antasync reset                                 Compare everything again next time (deletes nothing)
  antasync leave                                 Sign this device out (the files stay)
  antasync delete-server-data                    Delete everything on the server, for all devices

Options:
''';

class _UserError implements Exception {
  _UserError(this.message);
  final String message;
}

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('server', help: 'Address of the server, for example https://sync.example.org')
    ..addOption('folder', help: 'Folder to sync')
    ..addOption('name', help: 'Name of this device', defaultsTo: Platform.localHostname)
    ..addOption('days', help: 'Days until a link stops working, 0 for no end', defaultsTo: '7')
    ..addFlag('allow-http', negatable: false, help: 'Allow a connection without TLS')
    ..addFlag('allow-mass-deletion', negatable: false, help: 'Delete even if very many files are missing')
    ..addFlag('move', negatable: false, help: 'Move the files along when changing the folder')
    ..addFlag('help', abbr: 'h', negatable: false, help: 'This help');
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
    _fail('Invalid input: ${e.message}');
  } on OfflineException catch (e) {
    _fail('The server cannot be reached (${e.cause}).');
  } on FileOperationException catch (e) {
    _fail(switch (e.reason) {
      FileOperationError.containsSettings =>
        'This folder contains the settings of AnTaSync with the key, or lies in them. Choose another one, for '
            'example a folder below your home folder.',
      FileOperationError.exists => 'The new folder is not empty.',
      FileOperationError.intoItself => 'One of these folders is inside the other.',
      FileOperationError.invalidName => 'This name cannot be used.',
    });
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
  if (vault == null) throw _UserError('Not set up yet. Start with "antasync create" or "antasync join".');
  switch (command) {
    case 'run':
      await _loop(vault, store);
    case 'sync':
      await _syncOnce(vault, args.flag('allow-mass-deletion'));
    case 'pair':
      final pairing = await vault.createPairingCode();
      final code = pairing.code.encode();
      _printQr(code);
      stdout.writeln('$code\n\nValid until ${_time(pairing.expiresAt)}, for one device only.');
      stdout.writeln('The code contains the key to your files. Do not share it.');
    case 'devices':
      for (final d in await vault.devices()) {
        stdout.writeln('${d.id}  ${d.name}${d.isThis ? ' (this device)' : ''}, last seen ${_time(d.lastSeen)}');
      }
    case 'remove':
      await vault.removeDevice(_argument(rest, 0, 'device ID'));
      stdout.writeln(
        'The device no longer has access. It keeps the files it already has. Open pairing codes are no longer valid.',
      );
    case 'history':
      final history = await vault.history(_argument(rest, 0, 'path'));
      for (final v in history.versions) {
        final what = v.manifest.deleted ? 'deleted' : '${v.manifest.size} bytes';
        stdout.writeln('${'${v.rev}'.padLeft(5)}  ${_time(v.createdAt)}  $what, by ${v.manifest.device}');
      }
      if (history.versioned == false) stdout.writeln('Older versions of this file are not kept.');
    case 'restore':
      final path = _argument(rest, 0, 'path');
      final rev = int.parse(_argument(rest, 1, 'revision'));
      final version = (await vault.history(path)).versions
          .where((v) => v.rev == rev && !v.manifest.deleted)
          .firstOrNull;
      if (version == null) throw _UserError('This version does not exist (any more).');
      await vault.restore(version);
      stdout.writeln('Restored. The next sync sends it to the other devices.');
    case 'versioning':
      final path = _argument(rest, 0, 'path');
      final versioned = switch (_argument(rest, 1, 'on or off')) {
        'on' => true,
        'off' => false,
        _ => throw _UserError('Say "on" or "off".'),
      };
      if (!versioned) {
        stdout.write(
          'This deletes the older versions of $path on ${vault.config.server}, and keeps no new ones. They cannot be '
          'restored any more.\nThe current file stays. Type DELETE to go on: ',
        );
        if (stdin.readLineSync(encoding: utf8)?.trim() != 'DELETE') throw _UserError('Nothing was changed.');
      }
      try {
        await vault.setVersioned(path, versioned);
      } on NotOnServerException {
        throw _UserError('The server does not have this file. Sync it first.');
      }
      stdout.writeln(
        versioned ? 'Older versions are kept from now on.' : 'Only the current version is kept from now on.',
      );
    case 'share':
      final path = _argument(rest, 0, 'path').replaceAll(RegExp(r'/+$'), '');
      if (!isValidPath(path, windows: false)) throw _UserError('Name a file or folder inside the synced folder.');
      final days = int.tryParse(args.option('days')!);
      if (days == null || days < 0 || days > 36500) throw _UserError('--days must be a whole number from 0 to 36500.');
      final expiresAt = days == 0 ? null : DateTime.now().add(Duration(days: days));
      try {
        stdout.writeln(await vault.createShare(path, expiresAt: expiresAt));
      } on NotSyncedException catch (e) {
        throw _UserError('Not in sync yet, so a link would lead to something else: ${e.path}');
      } on NotOnServerException {
        throw _UserError('The server has no such file, and no folder with files in it.');
      }
      stderr.writeln(
        'Anybody with this link can download $path as it is now, '
        '${expiresAt == null ? 'until you run "antasync unshare"' : 'until ${_time(expiresAt)}'}.',
      );
    case 'links':
      for (final share in await vault.shares()) {
        final end = share.expiresAt == null ? 'no end' : 'until ${_time(share.expiresAt!)}';
        stdout.writeln('${share.path ?? 'Unknown'}${share.isFolder ? '/' : ''}, $end\n  ${share.link ?? share.id}');
      }
    case 'unshare':
      final wanted = _argument(rest, 0, 'link');
      final share = (await vault.shares()).where((s) => '${s.link}' == wanted || s.id == wanted).firstOrNull;
      if (share == null) throw _UserError('There is no such link (any more). See "antasync links".');
      await vault.removeShare(share.id);
      stdout.writeln('The link no longer works. Files that somebody already downloaded stay with them.');
    case 'folder':
      final changed = vault.changeFolder(_argument(rest, 0, 'folder'), move: args.flag('move'));
      stdout.writeln('Now syncing ${changed.config.folder}. Restart AnTaSync if it is running.');
    case 'storage':
      _printUsage(await vault.usage());
    case 'delete-old-versions':
      stdout.write(
        'This deletes all older versions and deleted files on ${vault.config.server}. They cannot be restored any '
        'more.\nThe current files stay. Type DELETE to go on: ',
      );
      if (stdin.readLineSync(encoding: utf8)?.trim() != 'DELETE') throw _UserError('Nothing was deleted.');
      await vault.deleteOldVersions();
      _printUsage(await vault.usage());
    case 'recovery-key':
      stdout.writeln(await vault.keys.recoveryKey());
    case 'reset':
      vault.resetState();
      stdout.writeln('The next sync compares everything again.');
    case 'leave':
      await vault.leave();
      stdout.writeln('Signed out. The files in ${vault.config.folder} are still there.');
    case 'delete-server-data':
      stdout.write(
        'This deletes all files, versions and devices of your vault on ${vault.config.server}, for good and for all '
        'devices.\nThe files in the synced folders stay, but are no longer synced. Type DELETE to go on: ',
      );
      if (stdin.readLineSync(encoding: utf8)?.trim() != 'DELETE') throw _UserError('Nothing was deleted.');
      await vault.deleteFromServer();
      stdout.writeln('Deleted. The files in ${vault.config.folder} are still there.');
    default:
      throw _UserError('Unknown command: $command. See "antasync --help".');
  }
}

void _printUsage(StorageUsage usage) {
  String mb(int bytes) => '${(bytes / 1e6).toStringAsFixed(1)} MB';
  final limit = usage.limit;
  stdout.writeln('${mb(usage.used)}${limit == null ? '' : ' of ${mb(limit)}'} used on the server.');
  if (usage.old > 0) stdout.writeln('${mb(usage.old)} of it by older versions and deleted files.');
}

String _argument(List<String> rest, int index, String name) =>
    index < rest.length ? rest[index] : throw _UserError('Missing: $name');

Future<void> _setUp(String command, ArgResults args, ConfigStore store) async {
  if (store.load() != null) throw _UserError('This device is already set up. Sign out with "antasync leave".');
  final folder = args.option('folder') ?? (throw _UserError('Missing: --folder'));
  final name = args.option('name')!;

  Uri server() => checkServerUrl(args.option('server') ?? (throw _UserError('Missing: --server')));
  void checkTls(Uri server) {
    if (isPlainHttp(server) && !args.flag('allow-http')) {
      throw _UserError(
        'The connection to $server is not protected by TLS. The files would stay encrypted, but others on the '
        'network could read the access token. If you want that, add --allow-http.',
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
        setupToken: _ask('Setup token of the server, or code of your invitation'),
        deviceName: name,
        folder: folder,
      );
      stdout.writeln(
        '\nYour recovery key:\n\n  ${await vault.keys.recoveryKey()}\n\n'
        'Keep it in a safe place, such as a password manager. Without it and without a connected device, the '
        'files on the server are lost.\n\nContinue with "antasync run" and "antasync pair".',
      );
    case 'join':
      final code = PairingCode.decode(_ask('Pairing code'));
      checkTls(code.server);
      await Vault.join(store, code: code, deviceName: name, folder: folder);
      stdout.writeln('Connected to ${code.server}. Continue with "antasync run".');
    case 'recover':
      final url = server();
      checkTls(url);
      final key = await decodeRecoveryKey(_ask('Recovery key'));
      final invite = _ask('Invite (on the server: node antasync-server.cjs invite)').trim();
      await Vault.join(
        store,
        code: PairingCode(server: url, masterKey: key, invite: invite),
        deviceName: name,
        folder: folder,
      );
      stdout.writeln('Connected to $url. Continue with "antasync run".');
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
    stdout.writeln('${r.uploaded} uploaded, ${r.downloaded} downloaded, ${r.deleted} deleted.');
    for (final path in r.conflicts) {
      stdout.writeln('Conflict, kept both versions: $path');
    }
    r.issues.forEach(_printIssue);
    if (r.issues.isNotEmpty) exitCode = 2;
  } finally {
    engine.close();
  }
}

Future<void> _loop(Vault vault, ConfigStore store) async {
  stdout.writeln('Syncing ${vault.config.folder}. Stop with Ctrl+C.');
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
    IssueKind.unreadable => 'Cannot be read',
    IssueKind.badName => 'Name is not supported',
    IssueKind.caseCollision => 'Name differs only in upper and lower case',
    IssueKind.link => 'A symbolic link took its place, what is behind it is not synced',
    IssueKind.fileError => 'Error (${issue.detail})',
    IssueKind.damaged => 'Damaged or altered on the server, or from a newer version of AnTaSync',
    IssueKind.changing => 'Changes faster than it can be downloaded',
    IssueKind.quota => 'No room left on the server, see "antasync storage"',
  };
  stderr.writeln('$what: ${issue.path.isEmpty ? p.current : issue.path}');
}

String _describe(SyncStatus status) => switch (status.problem) {
  null => switch (status.phase) {
    SyncPhase.offline => 'The server cannot be reached.',
    SyncPhase.busy => 'AnTaSync is already syncing this folder.',
    _ => status.issues.isEmpty ? 'Everything is up to date.' : 'Synced, ${status.issues.length} files need attention.',
  },
  SyncProblem.signedOut => 'This device no longer has access to the vault, or the token is wrong.',
  SyncProblem.notApproved =>
    'The operator of the server has to approve you first. Name them your vault: ${status.detail}. '
        'Syncing works as soon as they have done so.',
  SyncProblem.folderMissing => 'The folder is not there. Is the drive mounted?',
  SyncProblem.massDeletion =>
    'Suspiciously many files are missing (${status.detail}). Nothing was deleted. If this is intended: '
        '"antasync sync --allow-mass-deletion". If not: "antasync reset" brings them back.',
  SyncProblem.serverRollback =>
    'The server is behind its earlier state, for example after a restored backup. "antasync reset" compares again.',
  SyncProblem.damagedData => 'Unexpected data from the server: ${status.detail}',
  SyncProblem.serverError => switch (status.detail) {
    '507 user-limit' => 'The server takes no more users. Please ask its operator.',
    '403 invalid-invite' => 'The invite has expired, was already used or belongs to another vault.',
    '200 protocol-mismatch' => 'AnTaSync and the server do not match. Please update both.',
    '200 not-antasync' => 'There is no AnTaSync server at this address.',
    '507 storage-full' => 'The server is out of storage.',
    _ => 'The server reports an error: ${status.detail}',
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
