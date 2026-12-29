import 'dart:async';

import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'desktop.dart';
import 'messages.dart';

enum _Step { waiting, asked, handing, done }

/// Shows two codes that bring another device into the vault: a short one to type, and one to scan.
class PairingPage extends StatefulWidget {
  const PairingPage({super.key, required this.vault});

  final Vault vault;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> {
  var _step = _Step.waiting;
  PairingOffer? _offer;

  /// The device that wants to get in.
  String _name = '';
  Object? _problem;

  /// Whether the device may have got the key before the [_problem].
  bool _mayHaveKey = false;

  /// Counts the offers, so that one that was replaced notices.
  int _turn = 0;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _turn++;
    // The device that is being let in still has to get its answer.
    if (_step == _Step.waiting || (_step == _Step.asked && !_isUncertain)) unawaited(_offer?.cancel());
    super.dispose();
  }

  Future<void> _start() async {
    final turn = ++_turn;
    setState(() {
      _step = _Step.waiting;
      _offer = null;
      _problem = null;
      _mayHaveKey = false;
    });
    PairingOffer? offer;
    try {
      offer = await widget.vault.offerPairing();
      if (turn != _turn) return await offer.cancel();
      setState(() => _offer = offer);
      final name = await offer.request();
      if (turn != _turn) return;
      setState(() {
        _name = name;
        _step = _Step.asked;
      });
    } on Object catch (e) {
      offer?.close();
      if (turn == _turn) {
        setState(() {
          _offer = null;
          _problem = e;
        });
      }
    }
  }

  Future<void> _accept() async {
    final offer = _offer!;
    setState(() => _step = _Step.handing);
    try {
      await offer.accept();
      offer.close();
      if (mounted) setState(() => _step = _Step.done);
    } on PairingException catch (e) {
      offer.close();
      if (!mounted) return;
      setState(() {
        _step = _Step.waiting;
        _offer = null;
        _problem = e;
        _mayHaveKey = offer.mayHaveKey;
      });
    } on Object catch (e) {
      // They can try again. If the other device may have the key already, the page no longer offers to refuse.
      if (!mounted) return offer.close();
      setState(() => _step = _Step.asked);
      showMessage(context, describeError(e));
    }
  }

  void _refuse() {
    unawaited(_offer?.cancel());
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Pair a device')),
    body: PageBody(
      children: switch (_step) {
        _Step.waiting => [
          const Text('Install AnTaSync on the other device, choose “Pair” there, and enter this code:'),
          const SizedBox(height: 16),
          _shortCode(context),
          const Divider(height: 48),
          const Text('Or scan this one with the camera of the other device:'),
          const SizedBox(height: 16),
          _LongCode(vault: widget.vault),
        ],
        _Step.asked || _Step.handing => [_question(context)],
        _Step.done => [
          const Icon(Icons.check_circle, size: 64),
          const SizedBox(height: 16),
          Text(
            '“$_name” can fetch the key now. You find it under “Devices” once it is connected. If it is not there soon, '
            'pair it again.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          Center(
            child: FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
          ),
        ],
      },
    ),
  );

  Widget _shortCode(BuildContext context) {
    final theme = Theme.of(context).textTheme;
    if (_problem case final problem?) {
      return Column(
        spacing: 8,
        children: [
          Text(switch (problem) {
            _ when _mayHaveKey =>
              'The code is no longer valid, but “$_name” may have got the key before. Look under “Devices”, and lock it out '
                  'if you do not want it.',
            PairingException(problem: PairingProblem.wrongCode) =>
              'Someone entered a wrong code, so it is no longer valid.',
            PairingException(problem: PairingProblem.ended) => 'The code is no longer valid.',
            PairingException(problem: PairingProblem.unsupported) =>
              'The server does not support short codes yet. Please ask its operator to update it.',
            _ => describeError(problem),
          }, textAlign: TextAlign.center),
          if (problem is! PairingException || problem.problem != PairingProblem.unsupported)
            FilledButton.tonal(onPressed: _start, child: const Text('New code')),
        ],
      );
    }
    final offer = _offer;
    if (offer == null) return const Center(child: CircularProgressIndicator());
    return Column(
      spacing: 8,
      children: [
        FittedBox(
          child: SelectableText(
            '${offer.code}',
            style: theme.displayMedium?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ),
        Text('Server: ${widget.vault.config.server}', textAlign: TextAlign.center),
        Text(
          'Valid until ${formatTime(offer.expiresAt)}, for one try. Keep this page open, because you have to confirm here.',
          textAlign: TextAlign.center,
          style: theme.bodySmall,
        ),
      ],
    );
  }

  /// The connection broke while the key was handed over.
  bool get _isUncertain => _step == _Step.asked && (_offer?.mayHaveKey ?? false);

  Widget _question(BuildContext context) => Column(
    spacing: 16,
    children: [
      const Icon(Icons.devices, size: 64),
      Text('Connect “$_name”?', style: Theme.of(context).textTheme.headlineSmall, textAlign: TextAlign.center),
      Text(
        _isUncertain
            ? 'The connection broke, and the device may have the key already. Try again. If you do not want it any more, '
                  'look under “Devices” and lock it out there.'
            : 'It gets the key to all your files. Only go on if this is the device on which you just entered the code.',
        textAlign: TextAlign.center,
      ),
      Wrap(
        spacing: 8,
        children: [
          if (!_isUncertain) TextButton(onPressed: _step == _Step.asked ? _refuse : null, child: const Text('Refuse')),
          FilledButton(
            onPressed: _step == _Step.asked ? _accept : null,
            child: Text(_isUncertain ? 'Try again' : 'Connect'),
          ),
        ],
      ),
    ],
  );
}

/// The code with the key in it, to scan or to copy.
class _LongCode extends StatelessWidget {
  const _LongCode({required this.vault});

  final Vault vault;

  @override
  Widget build(BuildContext context) => Loader(
    load: vault.createPairingCode,
    builder: (context, pairing, reload) {
      final code = pairing.code.encode();
      return Column(
        children: [
          Container(
            color: Colors.white,
            padding: const EdgeInsets.all(16),
            child: CustomPaint(size: const Size.square(300), painter: _QrPainter(qrModules(code))),
          ),
          const SizedBox(height: 16),
          Text('Valid until ${formatTime(pairing.expiresAt)}, for one device.', textAlign: TextAlign.center),
          const SizedBox(height: 8),
          const Text(
            'The code contains the key to your files. Show it to no one, and do not send it by '
            'email or chat.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            children: [
              TextButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: code));
                  if (context.mounted) showMessage(context, 'Copied. Clear the clipboard afterwards.');
                },
                icon: const Icon(Icons.copy),
                label: const Text('Copy as text'),
              ),
              TextButton.icon(onPressed: reload, icon: const Icon(Icons.refresh), label: const Text('New QR code')),
            ],
          ),
        ],
      );
    },
  );
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.modules);

  final List<List<bool>> modules;

  @override
  void paint(Canvas canvas, Size size) {
    final unit = size.width / modules.length;
    // Without antialiasing there are no hairlines between the modules.
    final paint = Paint()
      ..color = Colors.black
      ..isAntiAlias = false;
    for (final (y, row) in modules.indexed) {
      for (final (x, dark) in row.indexed) {
        if (dark) canvas.drawRect(Rect.fromLTRB(x * unit, y * unit, (x + 1) * unit, (y + 1) * unit), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.modules != modules;
}

class DevicesPage extends StatelessWidget {
  const DevicesPage({super.key, required this.vault});

  final Vault vault;

  void _pair(BuildContext context) =>
      Navigator.push(context, MaterialPageRoute<void>(builder: (_) => PairingPage(vault: vault)));

  Future<void> _remove(BuildContext context, VaultDevice device, VoidCallback reload) async {
    final yes = await confirm(
      context,
      title: 'Lock out ${device.name}?',
      text:
          'From now on the device cannot load or change anything. It keeps the files and keys it already '
          'has.',
      action: 'Lock out',
    );
    if (!yes) return;
    try {
      await vault.removeDevice(device.id);
      reload();
    } on Exception catch (e) {
      if (context.mounted) showMessage(context, describeError(e));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Devices'),
      actions: [
        if (isDesktop)
          FilledButton.icon(
            onPressed: () => _pair(context),
            icon: const Icon(Icons.qr_code),
            label: const Text('Pair a device'),
          ),
        const SizedBox(width: 12),
      ],
    ),
    floatingActionButton: isDesktop
        ? null
        : FloatingActionButton.extended(
            onPressed: () => _pair(context),
            icon: const Icon(Icons.qr_code),
            label: const Text('Pair a device'),
          ),
    body: Loader(
      load: vault.devices,
      builder: (context, devices, reload) => PageBody(
        children: [
          for (final device in devices)
            ListTile(
              leading: const Icon(Icons.devices),
              title: Text(device.isThis ? '${device.name} (this device)' : device.name),
              subtitle: Text('Last connected ${formatTime(device.lastSeen)}'),
              trailing: device.isThis
                  ? null
                  : IconButton(
                      tooltip: 'Lock out',
                      icon: const Icon(Icons.block),
                      onPressed: () => _remove(context, device, reload),
                    ),
            ),
        ],
      ),
    ),
  );
}
