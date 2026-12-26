import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';

import 'controller.dart';
import 'folder_picker.dart';
import 'messages.dart';
import 'recovery_page.dart';

enum _Way { join, create, recover }

/// Connects this device to a new or an existing vault.
class SetupPage extends StatefulWidget {
  const SetupPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> {
  var _way = _Way.join;
  final _code = TextEditingController();
  final _server = TextEditingController(text: 'https://');
  final _token = TextEditingController();
  final _recoveryKey = TextEditingController();
  final _invite = TextEditingController();
  final _name = TextEditingController(text: Platform.isAndroid ? 'Handy' : Platform.localHostname);
  String _folder = defaultFolder;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    for (final c in [_code, _server, _token, _recoveryKey, _invite, _name]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<bool> _storageAccess() async =>
      !Platform.isAndroid || await Permission.manageExternalStorage.request().isGranted;

  Future<void> _chooseFolder() async {
    if (!await _storageAccess()) {
      setState(() => _error = 'Ohne Zugriff auf die Dateien kann AnTaSync keinen Ordner synchronisieren.');
      return;
    }
    if (!mounted) return;
    final folder = await pickFolder(context, _folder);
    if (folder != null) setState(() => _folder = folder);
  }

  Future<void> _scan() async {
    final text = await Navigator.push(context, MaterialPageRoute<String>(builder: (_) => const _ScanPage()));
    if (text != null) setState(() => _code.text = text);
  }

  Future<bool> _acceptServer(Uri server) async =>
      !isPlainHttp(server) ||
      await confirm(
        context,
        title: 'Verbindung ohne TLS?',
        text:
            'Die Verbindung zu $server ist nicht mit TLS geschützt. Deine Dateien bleiben verschlüsselt, aber wer '
            'im selben Netz mitliest, kann das Zugriffstoken stehlen und Dateien im Tresor löschen.',
        action: 'Trotzdem verbinden',
      );

  Future<Vault?> _connect() async {
    final name = _name.text.trim();
    if (name.isEmpty) throw const FormatException('Bitte gib dem Gerät einen Namen.');
    final store = widget.controller.store;
    switch (_way) {
      case _Way.join:
        final code = _parse(() => PairingCode.decode(_code.text), 'Das ist kein vollständiger Kopplungscode.');
        if (!await _acceptServer(code.server)) return null;
        return Vault.join(store, code: code, deviceName: name, folder: _folder);
      case _Way.create:
        final server = _parse(() => checkServerUrl(_server.text), 'Die Adresse des Servers stimmt nicht.');
        if (!await _acceptServer(server)) return null;
        return Vault.create(store, server: server, setupToken: _token.text.trim(), deviceName: name, folder: _folder);
      case _Way.recover:
        final server = _parse(() => checkServerUrl(_server.text), 'Die Adresse des Servers stimmt nicht.');
        final key = await decodeRecoveryKey(_recoveryKey.text).onError<FormatException>(
          (_, _) => throw const FormatException('Der Wiederherstellungsschlüssel enthält einen Tippfehler.'),
        );
        if (!await _acceptServer(server)) return null;
        final code = PairingCode(server: server, masterKey: key, invite: _invite.text.trim());
        return Vault.join(store, code: code, deviceName: name, folder: _folder);
    }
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
        throw const FormatException('Ohne Zugriff auf die Dateien kann AnTaSync keinen Ordner synchronisieren.');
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
      if (mounted) setState(() => _error = e is FormatException ? e.message : describeError(e));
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
      appBar: AppBar(title: const Text('AnTaSync einrichten')),
      body: PageBody(
        children: [
          SegmentedButton<_Way>(
            segments: const [
              ButtonSegment(value: _Way.join, label: Text('Koppeln')),
              ButtonSegment(value: _Way.create, label: Text('Neu')),
              ButtonSegment(value: _Way.recover, label: Text('Retten')),
            ],
            selected: {_way},
            onSelectionChanged: _busy ? null : (s) => setState(() => _way = s.single),
          ),
          const SizedBox(height: 16),
          Text(switch (_way) {
            _Way.join => 'Öffne AnTaSync auf einem Gerät, das schon synchronisiert, und wähle dort „Gerät koppeln“.',
            _Way.create =>
              'Für das erste Gerät. Der Schlüssel entsteht hier und verlässt deine Geräte nie. Der Server kann '
                  'deine Dateien nicht lesen.',
            _Way.recover => 'Wenn kein verbundenes Gerät mehr da ist, aber der Wiederherstellungsschlüssel.',
          }, style: theme.textTheme.bodyMedium),
          const SizedBox(height: 16),
          ...switch (_way) {
            _Way.join => [
              if (Platform.isAndroid) ...[
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : _scan,
                  icon: const Icon(Icons.qr_code_scanner),
                  label: const Text('QR-Code scannen'),
                ),
                const SizedBox(height: 16),
              ],
              _field(_code, 'Kopplungscode', help: 'Beginnt mit antasync1:', secret: true),
            ],
            _Way.create => [
              _field(_server, 'Adresse des Servers'),
              const SizedBox(height: 16),
              _field(
                _token,
                'Einrichtungstoken',
                help: 'Steht auf dem Server in der Datei setup-token im Datenordner.',
                secret: true,
              ),
            ],
            _Way.recover => [
              _field(_server, 'Adresse des Servers'),
              const SizedBox(height: 16),
              _field(_recoveryKey, 'Wiederherstellungsschlüssel', secret: true),
              const SizedBox(height: 16),
              _field(_invite, 'Einladung', help: 'Auf dem Server erzeugen: node antasync-server.cjs invite', secret: true),
            ],
          },
          const SizedBox(height: 16),
          _field(_name, 'Name dieses Geräts'),
          const SizedBox(height: 8),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Ordner'),
            subtitle: Text(_folder),
            trailing: TextButton(onPressed: _busy ? null : _chooseFolder, child: const Text('Ändern')),
          ),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
            ),
          const SizedBox(height: 8),
          FilledButton(
            onPressed: _busy ? null : _submit,
            child: _busy
                ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : Text(_way == _Way.create ? 'Tresor anlegen' : 'Verbinden'),
          ),
        ],
      ),
    );
  }
}

class _ScanPage extends StatefulWidget {
  const _ScanPage();

  @override
  State<_ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<_ScanPage> {
  bool _found = false;

  void _onDetect(BarcodeCapture capture) {
    for (final barcode in capture.barcodes) {
      final text = barcode.rawValue;
      if (_found || text == null) continue;
      try {
        PairingCode.decode(text);
      } on FormatException {
        continue;
      }
      _found = true;
      Navigator.pop(context, text);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('QR-Code scannen')),
    body: MobileScanner(
      onDetect: _onDetect,
      errorBuilder: (context, error) => const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('Die Kamera ist nicht verfügbar. Du kannst den Code auch als Text einfügen.'),
        ),
      ),
    ),
  );
}
