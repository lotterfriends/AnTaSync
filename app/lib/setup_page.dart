import 'dart:async';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import 'controller.dart';
import 'folder_picker.dart';
import 'links.dart';
import 'messages.dart';
import 'recovery_page.dart';
import 'scan_page.dart';

enum _Way { join, create, recover }

/// Connects this device to a new or an existing vault.
class SetupPage extends StatefulWidget {
  const SetupPage({super.key, required this.controller, this.links});

  final AppController controller;

  /// Links that open the app, which can be invitations.
  final AppLinks? links;

  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> {
  var _way = _Way.join;
  final _code = TextEditingController();
  final _pairServer = TextEditingController(text: defaultServer);
  final _server = TextEditingController(text: 'https://');
  final _token = TextEditingController();
  final _recoveryKey = TextEditingController();
  final _invite = TextEditingController();
  final _name = TextEditingController(text: Platform.isAndroid ? 'Phone' : Platform.localHostname);
  String _folder = defaultFolder;
  bool _busy = false;
  String? _error;

  /// While the other device has to confirm.
  PairingRequest? _request;
  bool _waiting = false;

  /// What a short code has brought. It works once, so it must not get lost if connecting fails afterwards.
  ({String entered, PairingCode code})? _received;

  @override
  void initState() {
    super.initState();
    // Someone may paste the whole link of an invitation in either field.
    _server.addListener(() => _takeInvitation(_server.text));
    _token.addListener(() => _takeInvitation(_token.text));
    widget.links?.addListener(_openLink);
    _openLink();
  }

  void _openLink() {
    if (_busy) return;
    // One to a shared folder has to wait until this device is set up.
    if (widget.links?.take(Invitation.tryParse) case final invitation?) _useInvitation(invitation);
  }

  void _takeInvitation(String text) {
    if (Invitation.tryParse(text) case final invitation?) _useInvitation(invitation);
  }

  void _useInvitation(Invitation invitation) {
    _server.text = '${invitation.server}';
    _token.text = invitation.code;
    setState(() {
      _way = _Way.create;
      _error = null;
    });
  }

  @override
  void dispose() {
    widget.links?.removeListener(_openLink);
    unawaited(_request?.cancel());
    for (final c in [_code, _pairServer, _server, _token, _recoveryKey, _invite, _name]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<bool> _storageAccess() async =>
      !Platform.isAndroid || await Permission.manageExternalStorage.request().isGranted;

  Future<void> _chooseFolder() async {
    if (!await _storageAccess()) {
      setState(() => _error = 'AnTaSync needs access to your files to sync a folder.');
      return;
    }
    if (!mounted) return;
    final folder = await pickFolder(context, _folder);
    if (folder != null) setState(() => _folder = folder);
  }

  Future<void> _scan() async {
    final text = await Navigator.push(context, MaterialPageRoute<String>(builder: (_) => const ScanPage()));
    if (text != null) setState(() => _code.text = text);
  }

  Future<bool> _acceptServer(Uri server) async =>
      !isPlainHttp(server) ||
      await confirm(
        context,
        title: 'Connect without TLS?',
        text:
            'The connection to $server is not protected by TLS. Your files stay encrypted, but anyone listening on '
            'the same network can steal the access token and delete files in the vault.',
        action: 'Connect anyway',
      );

  Future<Vault?> _connect() async {
    final name = _name.text.trim();
    if (name.isEmpty) throw const FormatException('Please give this device a name.');
    final store = widget.controller.store;
    switch (_way) {
      case _Way.join:
        final code = await _pairingCode(name);
        if (code == null) return null;
        return Vault.join(store, code: code, deviceName: name, folder: _folder);
      case _Way.create:
        final server = _parse(() => checkServerUrl(_server.text), 'The server address is not valid.');
        if (!await _acceptServer(server)) return null;
        return Vault.create(store, server: server, setupToken: _token.text.trim(), deviceName: name, folder: _folder);
      case _Way.recover:
        final server = _parse(() => checkServerUrl(_server.text), 'The server address is not valid.');
        final key = await decodeRecoveryKey(_recoveryKey.text)
            .onError<FormatException>((_, _) => throw const FormatException('The recovery key contains a typo.'));
        if (!await _acceptServer(server)) return null;
        final code = PairingCode(server: server, masterKey: key, invite: _invite.text.trim());
        return Vault.join(store, code: code, deviceName: name, folder: _folder);
    }
  }

  /// Null if the user would rather not connect.
  Future<PairingCode?> _pairingCode(String name) async {
    final short = ShortCode.tryParse(_code.text);
    if (short == null) {
      final code = _parse(() => PairingCode.decode(_code.text), 'This is not a complete pairing code.');
      return await _acceptServer(code.server) ? code : null;
    }
    final server = _parse(() => checkServerUrl(_pairServer.text), 'The server address is not valid.');
    final entered = '$short $server';
    if (_received case final received? when received.entered == entered) return received.code;
    if (!await _acceptServer(server) || !mounted) return null;
    widget.controller.store.checkFolder(_folder);
    final request = _request = PairingRequest(server);
    try {
      final code = await request.send(
        short,
        deviceName: name,
        onWaiting: () {
          if (mounted) setState(() => _waiting = true);
        },
      );
      _received = (entered: entered, code: code);
      return code;
    } on Exception {
      // It must not be tried twice.
      if (mounted && request.isCodeUsed) _code.clear();
      // The user has cancelled it.
      if (_request != request) return null;
      rethrow;
    } finally {
      _request = null;
      if (mounted) setState(() => _waiting = false);
    }
  }

  void _cancel() {
    final request = _request;
    _request = null;
    unawaited(request?.cancel());
  }

  T _parse<T>(T Function() parse, String message) {
    try {
      return parse();
    } on FormatException {
      throw FormatException(message);
    }
  }

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!await _storageAccess()) {
        throw const FormatException('AnTaSync needs access to your files to sync a folder.');
      }
      final vault = await _connect();
      if (vault == null || !mounted) return;
      if (_way == _Way.create) {
        final key = await vault.keys.recoveryKey();
        if (!mounted) return;
        await Navigator.push(
          context,
          MaterialPageRoute<void>(builder: (_) => RecoveryPage(recoveryKey: key, firstTime: true)),
        );
      }
      await widget.controller.adopt(vault);
    } on Object catch (e) {
      if (mounted) {
        setState(
          () => _error = switch (e) {
            FormatException() => e.message,
            AuthException() when _way == _Way.create =>
              'The setup token is wrong. The code of an invitation works only once, and for 14 days.',
            _ => describeError(e),
          },
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _field(TextEditingController controller, String label, {String? help, bool secret = false}) => TextField(
    controller: controller,
    enabled: !_busy,
    autocorrect: false,
    enableSuggestions: !secret,
    decoration: InputDecoration(
      labelText: label,
      helperText: help,
      helperMaxLines: 3,
      border: const OutlineInputBorder(),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: const Text('Set up AnTaSync')),
      body: PageBody(
        children: [
          SegmentedButton<_Way>(
            segments: const [
              ButtonSegment(value: _Way.join, label: Text('Pair')),
              ButtonSegment(value: _Way.create, label: Text('New')),
              ButtonSegment(value: _Way.recover, label: Text('Recover')),
            ],
            selected: {_way},
            onSelectionChanged: _busy ? null : (s) => setState(() => _way = s.single),
          ),
          const SizedBox(height: 16),
          Text(switch (_way) {
            _Way.join => 'Open AnTaSync on a device that already syncs and choose “Pair a device” there.',
            _Way.create =>
              'For your first device, with an invitation or the setup token of the server. The key is created here and never leaves your devices. The server cannot '
                  'read your files.',
            _Way.recover => 'For when no connected device is left, but you have the recovery key.',
          }, style: theme.textTheme.bodyMedium),
          const SizedBox(height: 16),
          ...switch (_way) {
            _Way.join => [
              FilledButton.tonalIcon(
                onPressed: _busy ? null : _scan,
                icon: const Icon(Icons.qr_code_scanner),
                label: const Text('Scan QR code'),
              ),
              const SizedBox(height: 16),
              _field(
                _code,
                'Code',
                help: 'The nine digits that the other device shows, or the long code that starts with antasync1:',
                secret: true,
              ),
              // The long code brings its server along.
              ListenableBuilder(
                listenable: _code,
                builder: (context, _) => _code.text.trimLeft().startsWith('antasync')
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: _field(_pairServer, 'Server address', help: 'The other device shows it below the code.'),
                      ),
              ),
            ],
            _Way.create => [
              _field(_server, 'Server address'),
              const SizedBox(height: 16),
              _field(
                _token,
                'Setup token, or code of your invitation',
                help:
                    'You can also paste the link of the invitation. The setup token is on the server, in the file '
                    'setup-token in the data folder.',
                secret: true,
              ),
            ],
            _Way.recover => [
              _field(_server, 'Server address'),
              const SizedBox(height: 16),
              _field(_recoveryKey, 'Recovery key', secret: true),
              const SizedBox(height: 16),
              _field(
                _invite,
                'Invite',
                help: 'Create it on the server:  node antasync-server.cjs invite',
                secret: true,
              ),
            ],
          },
          const SizedBox(height: 16),
          _field(_name, 'Name of this device'),
          const SizedBox(height: 8),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Folder'),
            subtitle: Text(_folder),
            trailing: TextButton(onPressed: _busy ? null : _chooseFolder, child: const Text('Change')),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            ),
          if (_waiting)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                children: [
                  Expanded(child: Text('Now confirm on the other device that “${_name.text.trim()}” may connect.')),
                  TextButton(onPressed: _cancel, child: const Text('Cancel')),
                ],
              ),
            ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: _busy
                ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : Text(_way == _Way.create ? 'Create vault' : 'Connect'),
          ),
        ],
      ),
    );
  }
}
