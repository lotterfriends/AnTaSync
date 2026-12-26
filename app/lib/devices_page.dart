import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'messages.dart';

/// Shows a code that brings another device into the vault.
class PairingPage extends StatelessWidget {
  const PairingPage({super.key, required this.vault});

  final Vault vault;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Pair a device')),
    body: Loader(
      load: vault.createPairingCode,
      builder: (context, pairing, reload) {
        final code = pairing.code.encode();
        return PageBody(
          children: [
            const Text('Install AnTaSync on the other device, choose “Pair” there and scan this code.'),
            const SizedBox(height: 16),
            Center(
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(16),
                child: CustomPaint(size: const Size.square(300), painter: _QrPainter(qrModules(code))),
              ),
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
                TextButton.icon(onPressed: reload, icon: const Icon(Icons.refresh), label: const Text('New code')),
              ],
            ),
          ],
        );
      },
    ),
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
        if (Platform.isLinux)
          FilledButton.icon(
            onPressed: () => _pair(context),
            icon: const Icon(Icons.qr_code),
            label: const Text('Pair a device'),
          ),
        const SizedBox(width: 12),
      ],
    ),
    floatingActionButton: Platform.isLinux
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
