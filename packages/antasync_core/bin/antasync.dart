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
  antasync join --folder FOLDER                  Join a vault (asks for the pairing code;
                                                 a short one also the server)
  antasync recover --server URL --folder FOLDER  Join a vault with the recovery key
  antasync run                                   Keep syncing until Ctrl+C
  antasync sync                                  Sync once
  antasync pair                                  Pair another device (shows a QR code and a short code)
  antasync devices                               List the devices
  antasync remove DEVICE-ID                      Lock a device out
  antasync history PATH                          Show the versions of a file
  antasync restore PATH REVISION                 Bring back an old version
  antasync versioning PATH on|off                Keep older versions of a file or not, for all devices
  antasync link PATH  [--days N]                 Create a link to download a file or folder as it is now
  antasync links                                 List the links that work
  antasync unlink LINK                           Make a link stop working
  antasync share PATH --as NAME                  Let others edit a folder (NAME is how they see you)
  antasync shared                                List the shared folders
  antasync members PATH                          Show who is in a shared folder, and who wants to get in
  antasync invite PATH [EMAIL] [--days N]        Make a link to a shared folder, or invite someone by email
  antasync uninvite PATH INVITATION-ID           Withdraw a link or an invitation
  antasync accept --as NAME                      Accept an invitation to a shared folder (asks for the link)
  antasync admit PATH MEMBER-ID                  Let someone in who accepted an invitation by email
  antasync expel PATH MEMBER-ID                  Take someone out of a shared folder
  antasync unshare PATH                          Leave a shared folder, or end the sharing if it is yours
  antasync restore-shared PATH                   Download a shared folder again that was deleted here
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
    ..addOption('as', help: 'Your name, for the others in a shared folder')
    ..addOption('days', help: 'Days until a link stops working. For downloads, 0 means never', defaultsTo: '7')
    ..addFlag('force', negatable: false, help: 'Leave a shared folder even if files are missing here')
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
      FileOperationError.shared => 'It is a shared folder, or contains one.',
      FileOperationError.intoShared => 'A shared folder cannot be in another one.',
    });
  } on SharingException catch (e) {
    _fail(switch (e.problem) {
      SharingProblem.nested => 'A shared folder cannot be in another one.',
      SharingProblem.noFolder => 'There is no such folder in the synced folder.',
      SharingProblem.otherServer => 'This invitation is for another server than yours.',
      SharingProblem.incomplete =>
        'Not all files of the folder are on this device, see "antasync sync". To leave anyway, add --force.',
      SharingProblem.unsupported => 'The server does not support shared folders yet. Please update it.',
    });
  } on PairingException catch (e) {
    _fail(switch (e.problem) {
      PairingProblem.unknownCode =>
        'The server does not know this code. Check the first three digits and the address of the server, or make a new '
            'code: each one works once, and for 10 minutes.',
      PairingProblem.wrongCode => 'The code was wrong. Make a new one and try again.',
      PairingProblem.ended => 'The other device refused, the code was wrong, or the time is over. Make a new code.',
      PairingProblem.interrupted => 'The connection broke. Make a new code on the other device and try again.',
      PairingProblem.unsupported => 'The server does not support short codes yet. Use the QR code or the long code.',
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
      // A script only wants the code above.
      if (stdin.hasTerminal && stdout.hasTerminal) await _offerShortCode(vault);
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
    case 'link':
      final path = _argument(rest, 0, 'path').replaceAll(RegExp(r'/+$'), '');
      if (!isValidPath(path, windows: false)) throw _UserError('Name a file or folder inside the synced folder.');
      final days = int.tryParse(args.option('days')!);
      if (days == null || days < 0 || days > 36500) throw _UserError('--days must be a whole number from 0 to 36500.');
      final expiresAt = days == 0 ? null : DateTime.now().add(Duration(days: days));
      try {
        stdout.writeln(await vault.createShare(path, expiresAt: expiresAt));
      } on NotSyncedException catch (e) {
        throw _UserError('Not in sync yet, so a link would lead to something else: ${e.path}');
      } on LinkToSharedException {
        throw _UserError('Links do not work with shared folders yet, or with folders that contain one.');
      } on NotOnServerException {
        throw _UserError('The server has no such file, and no folder with files in it.');
      }
      stderr.writeln(
        'Anybody with this link can download $path as it is now, '
        '${expiresAt == null ? 'until you run "antasync unlink"' : 'until ${_time(expiresAt)}'}.',
      );
    case 'links':
      for (final share in await vault.shares()) {
        final end = share.expiresAt == null ? 'no end' : 'until ${_time(share.expiresAt!)}';
        stdout.writeln('${share.path ?? 'Unknown'}${share.isFolder ? '/' : ''}, $end\n  ${share.link ?? share.id}');
      }
    case 'unlink':
      final wanted = _argument(rest, 0, 'link');
      final share = (await vault.shares()).where((s) => '${s.link}' == wanted || s.id == wanted).firstOrNull;
      if (share == null) throw _UserError('There is no such link (any more). See "antasync links".');
      await vault.removeShare(share.id);
      stdout.writeln('The link no longer works. Files that somebody already downloaded stay with them.');
    case 'share':
      final path = _path(rest);
      final files = vault.knownFiles().where((file) => file.path.startsWith('$path/')).length;
      stdout.writeln(
        'Everyone you invite can change $path. The older versions of what is in it now are deleted (files: $files).',
      );
      await vault.sharing.share(path, me: _me(args));
      stdout.writeln('Shared with the next sync. Continue with "antasync invite".');
    case 'shared':
      for (final folder in await vault.sharing.list()) {
        final what = switch (folder) {
          (code: final code?, path: _, id: _, owner: _, waiting: _) => 'waiting to be let in, your number is $code',
          (owner: true, :final waiting, path: _, id: _, code: _) =>
            waiting == 0 ? 'yours' : 'yours, $waiting waiting to be let in',
          _ => 'shared with you',
        };
        stdout.writeln('${folder.path ?? 'Invitation'}: $what');
      }
    case 'members':
      final found = await vault.sharing.members(await _shared(vault, rest));
      for (final m in found.members) {
        final notes = [
          if (m.isThis) 'you',
          if (m.owner) 'owner',
          if (m.email.isNotEmpty) m.email,
          if (!m.active) 'waiting to be let in, ${m.code == null ? 'but the number is missing' : 'number ${m.code}'}',
        ];
        stdout.writeln('${m.id}  ${m.name}${notes.isEmpty ? '' : ' (${notes.join(', ')})'}');
      }
      for (final invite in found.invites) {
        final what = invite.email.isEmpty ? 'Link' : 'Invitation of ${invite.email}';
        stdout.writeln('${invite.id}  $what, valid until ${_time(invite.expiresAt)}');
      }
    case 'invite':
      final id = await _shared(vault, rest);
      if (rest.length > 1) {
        await vault.sharing.inviteByEmail(id, rest[1]);
        stdout.writeln('Sent. Once it is accepted, "antasync members" shows who wants to get in.');
      } else {
        final days = int.tryParse(args.option('days')!);
        if (days == null || days < 1 || days > 365) throw _UserError('--days must be between 1 and 365.');
        stdout.writeln('${await vault.sharing.createLink(id, days: days)}\n');
        stdout.writeln('Everyone who has this link can read and change the folder. Valid for $days days.');
      }
    case 'uninvite':
      await vault.sharing.removeInvite(await _shared(vault, rest), _argument(rest, 1, 'invitation ID'));
      stdout.writeln('The invitation is no longer valid.');
    case 'accept':
      final me = _me(args);
      final link = FolderLink.tryParse(_ask('Link')) ?? (throw _UserError('This is not a link to a shared folder.'));
      final offer = await vault.sharing.open(link);
      final code = await vault.sharing.accept(offer, me: me);
      stdout.writeln(
        code == null
            ? 'You are in. The next sync downloads "${offer.name}".'
            : 'The owner of the folder has to let you in now. Tell them this number, for example on the phone:\n\n  $code',
      );
    case 'admit':
      final id = await _shared(vault, rest);
      final member = _argument(rest, 1, 'member ID');
      final found = (await vault.sharing.members(id)).members
          .where((m) => m.id == member && m.code != null)
          .firstOrNull;
      if (found == null) throw _UserError('Nobody with this ID is waiting.');
      stdout.write(
        'The number of ${found.email} has to be ${found.code}. Ask them, not by email. If it is different, someone '
        'else is trying to get in.\nType SAME to go on: ',
      );
      if (stdin.readLineSync(encoding: utf8)?.trim() != 'SAME') throw _UserError('Nobody was let in.');
      await vault.sharing.admit(id, found);
      stdout.writeln('Done.');
    case 'expel':
      await vault.sharing.removeMember(await _shared(vault, rest), _argument(rest, 1, 'member ID'));
      stdout.writeln('They keep the files they already have. All links to this folder are no longer valid.');
    case 'unshare':
      final id = await _shared(vault, rest);
      await vault.leaveFolder(id, force: args.flag('force'));
      stdout.writeln('The files stay here, as normal files of your vault.');
    case 'restore-shared':
      vault.sharing.restoreHere(await _shared(vault, rest));
      stdout.writeln('The next sync downloads it again.');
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

String _path(List<String> rest) => p.split(p.normalize(_argument(rest, 0, 'path'))).join('/');

String _me(ArgResults args) => switch (args.option('as')?.trim()) {
  final name? when name.isNotEmpty => name,
  _ => throw _UserError('Missing: --as, your name for the others'),
};

/// The id of the shared folder that is named by its path.
Future<String> _shared(Vault vault, List<String> rest) async {
  final path = _path(rest);
  for (final folder in await vault.sharing.list()) {
    if (folder.path == path) return folder.id;
  }
  throw _UserError('$path is not a shared folder. See "antasync shared".');
}

void _printUsage(StorageUsage usage) {
  String mb(int bytes) => '${(bytes / 1e6).toStringAsFixed(1)} MB';
  final limit = usage.limit;
  stdout.writeln('${mb(usage.used)}${limit == null ? '' : ' of ${mb(limit)}'} used on the server.');
  if (usage.old > 0) stdout.writeln('${mb(usage.old)} of it by older versions and deleted files.');
}

String _argument(List<String> rest, int index, String name) =>
    index < rest.length ? rest[index] : throw _UserError('Missing: $name');

/// Lets someone type a few digits instead of the long code. Stays until they did.
Future<void> _offerShortCode(Vault vault) async {
  final PairingOffer offer;
  try {
    offer = await vault.offerPairing();
  } on Exception {
    stderr.writeln('\nThe server offers no short code at the moment. The codes above work without it.');
    return;
  }
  stdout.writeln(
    '\nOr enter this short code on the other device, with the server ${vault.config.server}:\n\n  ${offer.code}\n\n'
    'Valid until ${_time(offer.expiresAt)}. Waiting for the other device, end with Ctrl+C. The codes above also work without '
    'waiting.',
  );
  // Reads all the time, so that a key that was pressed while waiting does not answer the question.
  var asked = false;
  final answered = Completer<String>();
  stdin
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(
        (line) => asked && !answered.isCompleted ? answered.complete(line) : null,
        onDone: () => answered.isCompleted ? null : answered.complete(''),
      );
  final String name;
  try {
    name = await offer.request();
  } on PairingException catch (e) {
    if (e.problem != PairingProblem.ended) rethrow;
    stdout.writeln('The short code is no longer valid. To get a new one, run "antasync pair" again.');
    return;
  }
  asked = true;
  stdout.write('“$name” wants to connect. It gets the key to all your files. Is that your device? [y/N] ');
  final answer = (await answered.future).trim().toLowerCase();
  if (answer != 'y' && answer != 'yes') {
    await offer.cancel();
    throw _UserError('Refused.');
  }
  try {
    await offer.accept();
  } on Exception {
    if (!offer.mayHaveKey) rethrow;
    throw _UserError(
      '“$name” may have got the key or not, see "antasync devices". If it does not get in, pair it again.',
    );
  }
  stdout.writeln('“$name” can fetch the key now. Once it is connected, "antasync devices" lists it.');
}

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
      final text = _ask('Pairing code');
      final short = ShortCode.tryParse(text);
      final PairingCode code;
      if (short == null) {
        code = PairingCode.decode(text);
        checkTls(code.server);
      } else {
        final url = checkServerUrl(args.option('server') ?? _askServer());
        checkTls(url);
        store.checkFolder(p.normalize(p.absolute(folder)));
        code = await PairingRequest(url).send(
          short,
          deviceName: name,
          onWaiting: () => stdout.writeln('Now confirm on the other device that “$name” may connect …'),
        );
      }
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

/// Not silently the default: with another server, the code would be asked for in the wrong place.
String _askServer() {
  if (!stdin.hasTerminal) throw _UserError('Missing: --server');
  stdout.write('Server, as shown below the code [$defaultServer]: ');
  final text = stdin.readLineSync(encoding: utf8)?.trim() ?? '';
  return text.isEmpty ? defaultServer : text;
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
    r.requests.forEach(_printRequest);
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
  var requests = <String>[];
  worker.status.listen((status) {
    if (status.phase == SyncPhase.syncing || status.phase == SyncPhase.starting) return;
    final text = _describe(status);
    if (text != last) stdout.writeln('${_time(DateTime.now())}  $text');
    if (text != last) status.issues.forEach(_printIssue);
    status.requests.where((path) => !requests.contains(path)).forEach(_printRequest);
    requests = status.requests;
    last = text;
  });
  final stop = Completer<void>();
  void onSignal(ProcessSignal _) => stop.isCompleted ? null : stop.complete();
  ProcessSignal.sigint.watch().listen(onSignal);
  if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(onSignal);
  await stop.future;
  await worker.stop();
}

void _printRequest(String path) =>
    stdout.writeln('Someone wants to get into the shared folder $path. See "antasync members".');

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
    IssueKind.sharedFolderGone =>
      'The shared folder is not here any more. The others still have it. "antasync restore-shared" brings it back, '
          '"antasync unshare" leaves it',
    IssueKind.sharedFolderRefused => 'The server refuses the shared folder (${issue.detail})',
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
    '404 invalid-invite' => 'The invitation has expired, was withdrawn or already used.',
    '409 already-member' => 'You are already in this folder.',
    '403 no-access' => 'You have no access to this folder (any more).',
    '403 not-owner' => 'Only the owner of the folder can do that.',
    '503 mail-off' => 'This server does not send emails. Make a link instead.',
    '503 unknown-address' =>
      'The server does not know its own address, so it sends no invitations. Make a link, or set ANTASYNC_URL there.',
    '502 mail-failed' => 'The server could not send the email.',
    '429 too-many-requests' => 'Too many invitations in a short time. Try again later.',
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
