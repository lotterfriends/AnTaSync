import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'messages.dart';

/// Shows the recovery key, at the setup or later on request.
class RecoveryPage extends StatefulWidget {
  const RecoveryPage({super.key, required this.recoveryKey, this.firstTime = false});

  final String recoveryKey;
  final bool firstTime;

  @override
  State<RecoveryPage> createState() => _RecoveryPageState();
}

class _RecoveryPageState extends State<RecoveryPage> {
  late bool _saved = !widget.firstTime;

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: _saved,
    child: Scaffold(
      appBar: AppBar(title: const Text('Wiederherstellungsschlüssel'), automaticallyImplyLeading: !widget.firstTime),
      body: PageBody(
        children: [
          const Text(
            'Mit diesem Schlüssel kommst du wieder an deine Dateien, wenn alle Geräte verloren sind. Bewahre ihn '
            'zum Beispiel im Passwortmanager auf. Wer ihn hat, kann deine Dateien lesen. Niemand kann ihn dir '
            'ersetzen, auch der Server nicht.',
          ),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: SelectableText(
                widget.recoveryKey,
                style: Theme.of(context).textTheme.titleMedium?.copyWith(fontFamily: 'monospace', height: 1.6),
              ),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: widget.recoveryKey));
                if (context.mounted) showMessage(context, 'Kopiert. Leere danach die Zwischenablage.');
              },
              icon: const Icon(Icons.copy),
              label: const Text('Kopieren'),
            ),
          ),
          if (widget.firstTime) ...[
            CheckboxListTile(
              value: _saved,
              onChanged: (value) => setState(() => _saved = value!),
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('Ich habe den Schlüssel sicher aufbewahrt.'),
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _saved ? () => Navigator.pop(context) : null, child: const Text('Weiter')),
          ],
        ],
      ),
    ),
  );
}
