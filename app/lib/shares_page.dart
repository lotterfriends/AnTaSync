import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'messages.dart';

Future<void> _copy(BuildContext context, Uri link) async {
  await Clipboard.setData(ClipboardData(text: '$link'));
  if (context.mounted) showMessage(context, 'Link copied.');
}

/// Creates a link for downloading a file or folder, and shows it.
class ShareDialog extends StatefulWidget {
  const ShareDialog({super.key, required this.vault, required this.entry});

  final Vault vault;
  final FolderEntry entry;

  @override
  State<ShareDialog> createState() => _ShareDialogState();
}

class _ShareDialogState extends State<ShareDialog> {
  static const _choices = {1: 'After 1 day', 7: 'After 7 days', 30: 'After 30 days', 365: 'After 1 year', 0: 'Never'};

  int _days = 7;
  bool _busy = false;
  String? _error;
  ({Uri link, DateTime? expiresAt})? _created;

  Future<void> _create() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    final expiresAt = _days == 0 ? null : DateTime.now().add(Duration(days: _days));
    try {
      final link = await widget.vault.createShare(widget.entry.path, expiresAt: expiresAt);
      if (mounted) setState(() => _created = (link: link, expiresAt: expiresAt));
    } on Exception catch (e) {
      if (mounted) setState(() => _error = describeError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final created = _created;
    final colors = Theme.of(context).colorScheme;
    // Closing it does not stop the server from creating the link, which nobody would know of.
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: Text('Download link for ${p.posix.basename(widget.entry.path)}'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              spacing: 16,
              children: created == null
                  ? [
                      Text(
                        'Anybody with the link can download ${widget.entry.isFolder ? 'everything in this folder' : 'this file'} '
                        'as it is now, without an account. Later changes are not included.',
                      ),
                      DropdownButtonFormField<int>(
                        initialValue: _days,
                        decoration: const InputDecoration(labelText: 'The link stops working'),
                        items: [
                          for (final MapEntry(key: days, value: text) in _choices.entries)
                            DropdownMenuItem(value: days, child: Text(text)),
                        ],
                        onChanged: _busy ? null : (days) => setState(() => _days = days!),
                      ),
                      if (_error case final error?) Text(error, style: TextStyle(color: colors.error)),
                    ]
                  : [
                      SelectableText('${created.link}'),
                      Text(
                        '${created.expiresAt == null ? 'It works until you withdraw it' : 'It works until ${formatTime(created.expiresAt!)}'}. '
                        'The key to decrypt is part of the link, so send it only to people who may have the files. You can '
                        'withdraw it under “Download links”.',
                      ),
                    ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => Navigator.pop(context),
            child: Text(created == null ? 'Cancel' : 'Close'),
          ),
          if (created == null)
            FilledButton(onPressed: _busy ? null : _create, child: const Text('Create link'))
          else
            FilledButton.icon(
              onPressed: () => _copy(context, created.link),
              icon: const Icon(Icons.copy),
              label: const Text('Copy link'),
            ),
        ],
      ),
    );
  }
}

/// The links that work at the moment.
class SharesPage extends StatelessWidget {
  const SharesPage({super.key, required this.vault});

  final Vault vault;

  Future<void> _remove(BuildContext context, SharedLink share, VoidCallback reload) async {
    final yes = await confirm(
      context,
      title: 'Withdraw this link?',
      text: 'Nobody can download anything with it from now on. Files that somebody already downloaded stay with them.',
      action: 'Withdraw',
    );
    if (!yes) return;
    try {
      await vault.removeShare(share.id);
      reload();
    } on Exception catch (e) {
      if (context.mounted) showMessage(context, describeError(e));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Download links')),
    body: Loader(
      load: vault.shares,
      builder: (context, shares, reload) => shares.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(24),
                child: Text(
                  'There are no links. Create one with “Create a download link” in the menu of a file or folder.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : PageBody(
              children: [
                for (final share in shares)
                  ListTile(
                    leading: Icon(share.isFolder ? Icons.folder : Icons.insert_drive_file_outlined),
                    title: Text(share.path ?? 'Unknown'),
                    subtitle: Text(
                      share.expiresAt == null ? 'Works until you withdraw it' : 'Until ${formatTime(share.expiresAt!)}',
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (share.link case final link?)
                          IconButton(
                            tooltip: 'Copy link',
                            icon: const Icon(Icons.copy),
                            onPressed: () => _copy(context, link),
                          ),
                        IconButton(
                          tooltip: 'Withdraw',
                          icon: const Icon(Icons.link_off),
                          onPressed: () => _remove(context, share, reload),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
    ),
  );
}
