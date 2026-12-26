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
    appBar: AppBar(title: const Text('Gerät koppeln')),
    body: Loader(
      load: vault.createPairingCode,
      builder: (context, pairing, reload) {
        final code = pairing.code.encode();
        return PageBody(
          children: [
            const Text('Installiere AnTaSync auf dem anderen Gerät, wähle dort „Koppeln“ und scanne diesen Code.'),
            const SizedBox(height: 16),
            Center(
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(16),
                child: CustomPaint(size: const Size.square(300), painter: _QrPainter(qrModules(code))),
              ),
            ),
            const SizedBox(height: 16),
            Text('Gültig bis ${formatTime(pairing.expiresAt)}, für ein Gerät.', textAlign: TextAlign.center),
            const SizedBox(height: 8),
            const Text(
              'Der Code enthält den Schlüssel zu deinen Dateien. Zeig ihn niemandem und schick ihn nicht über '
              'E-Mail oder Chat.',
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
                    if (context.mounted) showMessage(context, 'Kopiert. Leere danach die Zwischenablage.');
                  },
                  icon: const Icon(Icons.copy),
                  label: const Text('Als Text kopieren'),
                ),
                TextButton.icon(onPressed: reload, icon: const Icon(Icons.refresh), label: const Text('Neuer Code')),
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

  Future<void> _remove(BuildContext context, VaultDevice device, VoidCallback reload) async {
    final yes = await confirm(
      context,
      title: '${device.name} aussperren?',
      text:
          'Das Gerät kann ab sofort nichts mehr laden oder ändern. Dateien und Schlüssel, die es schon hat, '
          'behält es.',
      action: 'Aussperren',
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
    appBar: AppBar(title: const Text('Geräte')),
    body: Loader(
      load: vault.devices,
      builder: (context, devices, reload) => PageBody(
        children: [
          for (final device in devices)
            ListTile(
              leading: const Icon(Icons.devices),
              title: Text(device.isThis ? '${device.name} (dieses Gerät)' : device.name),
              subtitle: Text('Zuletzt verbunden ${formatTime(device.lastSeen)}'),
              trailing: device.isThis
                  ? null
                  : IconButton(
                      tooltip: 'Aussperren',
                      icon: const Icon(Icons.block),
                      onPressed: () => _remove(context, device, reload),
                    ),
            ),
        ],
      ),
    ),
  );
}
