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
      appBar: AppBar(title: const Text('Recovery key'), automaticallyImplyLeading: !widget.firstTime),
      body: PageBody(
        children: [
          const Text(
            'This key gets you back to your files if all devices are lost. Keep it in a safe place, such as a '
            'password manager. Anyone who has it can read your files. Nobody can replace it for you, not even '
            'the server.',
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
                if (context.mounted) showMessage(context, 'Copied. Clear the clipboard afterwards.');
              },
              icon: const Icon(Icons.copy),
              label: const Text('Copy'),
            ),
          ),
          if (widget.firstTime) ...[
            CheckboxListTile(
              value: _saved,
              onChanged: (value) => setState(() => _saved = value!),
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('I have stored the key safely.'),
            ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _saved ? () => Navigator.pop(context) : null, child: const Text('Continue')),
          ],
        ],
      ),
    ),
  );
}
