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
      title: 'Gerät abmelden?',
      text:
          'AnTaSync vergisst den Schlüssel auf diesem Gerät. Die Dateien im Ordner bleiben. Ist das dein letztes '
          'Gerät, kommst du nur mit dem Wiederherstellungsschlüssel wieder an den Tresor.',
      action: 'Abmelden',
    );
    if (!yes || !context.mounted) return;
    try {
      await controller.leave();
    } on Exception catch (e) {
      if (!context.mounted) return;
      final force = await confirm(
        context,
        title: 'Trotzdem abmelden?',
        text:
            '${describeError(e)} Das Gerät bleibt dann in der Geräteliste stehen, bis du es auf einem anderen Gerät '
            'entfernst.',
        action: 'Trotzdem abmelden',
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
            title: const Text('Ordner'),
            subtitle: Text(vault.config.folder),
          ),
          ListTile(
            leading: const Icon(Icons.qr_code),
            title: const Text('Gerät koppeln'),
            subtitle: const Text('Ein weiteres Handy oder einen PC verbinden'),
            onTap: () => _open(context, PairingPage(vault: vault)),
          ),
          ListTile(
            leading: const Icon(Icons.devices),
            title: const Text('Geräte'),
            subtitle: const Text('Ansehen und aussperren'),
            onTap: () => _open(context, DevicesPage(vault: vault)),
          ),
          ListTile(
            leading: const Icon(Icons.history),
            title: const Text('Versionen'),
            subtitle: const Text('Ältere und gelöschte Dateien zurückholen'),
            onTap: () => _open(context, FilesPage(controller: controller)),
          ),
          const Divider(),
          if (Platform.isAndroid)
            SwitchListTile(
              secondary: const Icon(Icons.wifi),
              title: const Text('Im Hintergrund nur über WLAN'),
              value: controller.wifiOnly,
              onChanged: (value) => controller.wifiOnly = value,
            )
          else
            SwitchListTile(
              secondary: const Icon(Icons.power_settings_new),
              title: const Text('Mit der Sitzung starten'),
              subtitle: const Text('Im Hintergrund, ohne Fenster'),
              value: controller.autostart,
              onChanged: (value) => controller.autostart = value,
            ),
          ListTile(
            leading: const Icon(Icons.key),
            title: const Text('Wiederherstellungsschlüssel'),
            onTap: () async {
              final key = await vault.keys.recoveryKey();
              if (context.mounted) _open(context, RecoveryPage(recoveryKey: key));
            },
          ),
          ListTile(
            leading: const Icon(Icons.logout),
            title: const Text('Gerät abmelden'),
            onTap: () => _leave(context),
          ),
          if (!Platform.isAndroid)
            ListTile(
              leading: const Icon(Icons.close),
              title: const Text('Beenden'),
              subtitle: const Text('Das Fenster zu schließen beendet die Synchronisation nicht.'),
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
      SyncPhase.starting || SyncPhase.syncing => (Icons.sync, 'Synchronisiere …'),
      SyncPhase.idle when status.issues.isEmpty => (Icons.check_circle, 'Alles ist aktuell'),
      SyncPhase.idle => (Icons.warning_amber, 'Aktuell, bis auf ${status.issues.length} Dateien'),
      SyncPhase.offline => (Icons.cloud_off, 'Server nicht erreichbar'),
      SyncPhase.busy => (Icons.hourglass_empty, 'Eine andere Synchronisation läuft'),
      SyncPhase.needsAttention => (Icons.error_outline, _problemTitle(status)),
    };
    final detail = attention
        ? _problemText(status)
        : progress != null
        ? '${progress.done} von ${progress.total}: ${progress.path}'
        : status.lastSync == null
        ? 'Noch nie synchronisiert'
        : 'Zuletzt ${formatTime(status.lastSync!)}';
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
      FilledButton(onPressed: controller.compareAgain, child: const Text('Dateien zurückholen')),
      OutlinedButton(
        onPressed: () async {
          final yes = await confirm(
            context,
            title: 'Überall löschen?',
            text:
                'Die fehlenden Dateien verschwinden auch von allen anderen Geräten. Der Server hebt sie noch eine '
                'Weile auf, sodass du sie unter „Versionen“ zurückholen kannst.',
            action: 'Überall löschen',
          );
          if (yes) controller.syncNow(allowMassDeletion: true);
        },
        child: const Text('Überall löschen'),
      ),
    ],
    SyncProblem.serverRollback => [
      FilledButton(onPressed: controller.compareAgain, child: const Text('Neu vergleichen')),
    ],
    SyncProblem.signedOut => [
      FilledButton(onPressed: () => controller.leave(force: true), child: const Text('Neu einrichten')),
    ],
    _ => [
      FilledButton.tonal(
        onPressed: status.phase == SyncPhase.syncing ? null : controller.syncNow,
        child: const Text('Jetzt synchronisieren'),
      ),
    ],
  };

  String _problemTitle(SyncStatus status) => switch (status.problem) {
    SyncProblem.signedOut => 'Kein Zugriff mehr',
    SyncProblem.folderMissing => 'Ordner fehlt',
    SyncProblem.massDeletion => 'Viele Dateien fehlen',
    SyncProblem.serverRollback => 'Server auf älterem Stand',
    SyncProblem.serverError => 'Fehler auf dem Server',
    _ => 'Unerwarteter Fehler',
  };

  String _problemText(SyncStatus status) => switch (status.problem) {
    SyncProblem.signedOut => 'Dieses Gerät wurde aus dem Tresor entfernt. Die Dateien im Ordner sind noch da.',
    SyncProblem.folderMissing => 'Der synchronisierte Ordner ist nicht da. Ist das Laufwerk eingehängt?',
    SyncProblem.massDeletion =>
      'Im Ordner fehlen auf einmal ${status.detail.split('/').first} von ${status.detail.split('/').last} Dateien. '
          'Sicherheitshalber wurde auf den anderen Geräten nichts gelöscht.',
    SyncProblem.serverRollback =>
      'Der Server kennt weniger als beim letzten Mal, etwa nach einem eingespielten Backup. Beim neuen Vergleich '
          'geht keine Datei verloren.',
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
      title: Text('${issues.length} nicht synchronisiert'),
      children: [
        for (final issue in issues.take(100))
          ListTile(
            title: Text(issue.path.isEmpty ? 'Der ganze Ordner' : issue.path),
            subtitle: Text(describeIssue(issue)),
          ),
      ],
    ),
  );
}
