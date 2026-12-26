import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';

import 'controller.dart';
import 'devices_page.dart';
import 'messages.dart';
import 'recovery_page.dart';
import 'versions_page.dart';

class HomePage extends StatelessWidget {
  const HomePage({super.key, required this.controller});

  final AppController controller;

  void _open(BuildContext context, Widget page) =>
      Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));

  Future<void> _leave(BuildContext context) async {
    final yes = await confirm(
      context,
      title: 'Sign this device out?',
      text:
          'AnTaSync forgets the key on this device. The files in the folder stay. If this is your last device, '
          'only the recovery key can get you back into the vault.',
      action: 'Sign out',
    );
    if (!yes || !context.mounted) return;
    try {
      await controller.leave();
    } on Exception catch (e) {
      if (!context.mounted) return;
      final force = await confirm(
        context,
        title: 'Sign out anyway?',
        text:
            '${describeError(e)} The device then stays in the list of devices until you remove it on another '
            'device.',
        action: 'Sign out anyway',
      );
      if (force) await controller.leave(force: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final vault = controller.vault!;
    final status = controller.status;
    return Scaffold(
      appBar: AppBar(title: const Text('AnTaSync')),
      body: PageBody(
        children: [
          _StatusCard(controller: controller),
          if (status.issues.isNotEmpty) _IssuesCard(status.issues),
          const SizedBox(height: 8),
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Folder'),
            subtitle: Text(vault.config.folder),
          ),
          ListTile(
            leading: const Icon(Icons.qr_code),
            title: const Text('Pair a device'),
            subtitle: const Text('Connect another phone or PC'),
            onTap: () => _open(context, PairingPage(vault: vault)),
          ),
          ListTile(
            leading: const Icon(Icons.devices),
            title: const Text('Devices'),
            subtitle: const Text('View and lock out'),
            onTap: () => _open(context, DevicesPage(vault: vault)),
          ),
          ListTile(
            leading: const Icon(Icons.history),
            title: const Text('Versions'),
            subtitle: const Text('Bring back older and deleted files'),
            onTap: () => _open(context, FilesPage(controller: controller)),
          ),
          const Divider(),
          if (Platform.isAndroid)
            SwitchListTile(
              secondary: const Icon(Icons.wifi),
              title: const Text('Only use Wi-Fi in the background'),
              value: controller.wifiOnly,
              onChanged: (value) => controller.wifiOnly = value,
            )
          else
            SwitchListTile(
              secondary: const Icon(Icons.power_settings_new),
              title: const Text('Start when you log in'),
              subtitle: const Text('In the background, without a window'),
              value: controller.autostart,
              onChanged: (value) => controller.autostart = value,
            ),
          ListTile(
            leading: const Icon(Icons.key),
            title: const Text('Recovery key'),
            onTap: () async {
              final key = await vault.keys.recoveryKey();
              if (context.mounted) _open(context, RecoveryPage(recoveryKey: key));
            },
          ),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('Sign this device out'),
            onTap: () => _leave(context),
          ),
          if (!Platform.isAndroid)
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('Quit'),
              subtitle: const Text('Closing the window does not stop syncing.'),
              onTap: controller.quit,
            ),
        ],
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final status = controller.status;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final attention = status.phase == SyncPhase.needsAttention;
    final progress = status.progress;
    final (icon, title) = switch (status.phase) {
      SyncPhase.starting || SyncPhase.syncing => (Icons.sync, 'Syncing …'),
      SyncPhase.idle when status.issues.isEmpty => (Icons.check_circle, 'Everything is up to date'),
      SyncPhase.idle => (Icons.warning_amber, 'Up to date except for ${status.issues.length} files'),
      SyncPhase.offline => (Icons.cloud_off, 'Server unreachable'),
      SyncPhase.busy => (Icons.hourglass_empty, 'Another sync is running'),
      SyncPhase.needsAttention => (Icons.error_outline, _problemTitle(status)),
    };
    final detail = attention
        ? _problemText(status)
        : progress != null
        ? '${progress.done} of ${progress.total}: ${progress.path}'
        : status.lastSync == null
        ? 'Never synced'
        : 'Last synced ${formatTime(status.lastSync!)}';
    return Card(
      color: attention ? colors.errorContainer : colors.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12,
          children: [
            Row(
              spacing: 12,
              children: [
                Icon(icon, size: 32),
                Expanded(child: Text(title, style: theme.textTheme.titleLarge)),
              ],
            ),
            Text(detail, maxLines: attention ? null : 2, overflow: attention ? null : TextOverflow.ellipsis),
            if (progress != null && progress.total > 0) LinearProgressIndicator(value: progress.done / progress.total),
            Wrap(spacing: 8, runSpacing: 8, children: _actions(context, status)),
          ],
        ),
      ),
    );
  }

  List<Widget> _actions(BuildContext context, SyncStatus status) => switch (status.problem) {
    SyncProblem.massDeletion => [
      FilledButton(onPressed: controller.compareAgain, child: const Text('Bring files back')),
      OutlinedButton(
        onPressed: () async {
          final yes = await confirm(
            context,
            title: 'Delete everywhere?',
            text:
                'The missing files will also disappear from all other devices. The server keeps them for a while, so you '
                'can bring them back under “Versions”.',
            action: 'Delete everywhere',
          );
          if (yes) controller.syncNow(allowMassDeletion: true);
        },
        child: const Text('Delete everywhere'),
      ),
    ],
    SyncProblem.serverRollback => [
      FilledButton(onPressed: controller.compareAgain, child: const Text('Compare again')),
    ],
    SyncProblem.signedOut => [
      FilledButton(onPressed: () => controller.leave(force: true), child: const Text('Set up again')),
    ],
    _ => [
      FilledButton.tonal(
        onPressed: status.phase == SyncPhase.syncing ? null : controller.syncNow,
        child: const Text('Sync now'),
      ),
    ],
  };

  String _problemTitle(SyncStatus status) => switch (status.problem) {
    SyncProblem.signedOut => 'No longer connected',
    SyncProblem.folderMissing => 'Folder is missing',
    SyncProblem.massDeletion => 'Many files are missing',
    SyncProblem.serverRollback => 'Server is behind',
    SyncProblem.serverError => 'Server error',
    _ => 'Unexpected error',
  };

  String _problemText(SyncStatus status) => switch (status.problem) {
    SyncProblem.signedOut => 'This device was removed from the vault. The files in the folder are still there.',
    SyncProblem.folderMissing => 'The synced folder is not there. Is the drive mounted?',
    SyncProblem.massDeletion =>
      '${status.detail.split('/').first} of ${status.detail.split('/').last} files are suddenly gone from the folder. '
          'To be safe, nothing was deleted on the other devices.',
    SyncProblem.serverRollback =>
      'The server knows less than last time, for example after a restored backup. Comparing again '
          'does not lose any files.',
    _ => status.detail,
  };
}

class _IssuesCard extends StatelessWidget {
  const _IssuesCard(this.issues);

  final List<SyncIssue> issues;

  @override
  Widget build(BuildContext context) => Card(
    child: ExpansionTile(
      shape: const Border(),
      leading: const Icon(Icons.warning_amber),
      title: Text('${issues.length} not synced'),
      children: [
        for (final issue in issues.take(100))
          ListTile(
            title: Text(issue.path.isEmpty ? 'The whole folder' : issue.path),
            subtitle: Text(describeIssue(issue)),
          ),
      ],
    ),
  );
}
