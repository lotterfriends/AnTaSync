import 'package:material_ui/material_ui.dart';

import 'messages.dart';
import 'release.dart';
import 'updates.dart';

/// Shows a newer version and installs it.
class UpdateCard extends StatelessWidget {
  const UpdateCard({super.key, required this.updates});

  final Updates updates;

  Future<void> _install(BuildContext context, ReleasePackage found) async {
    final what = switch (updates.kind) {
      PackageKind.apk =>
        'After the download, Android asks whether to update the app. The first time, you have to allow AnTaSync to '
            'install apps.',
      PackageKind.deb => 'After the download, the system asks for your password. Then AnTaSync restarts.',
      PackageKind.dmg =>
        'The browser downloads the disk image. Then quit AnTaSync, open the disk image and replace the app in '
            '“Applications”.',
      _ => 'Then AnTaSync restarts.',
    };
    final yes = await confirm(
      context,
      title: updates.byHand ? 'Download AnTaSync ${found.version}?' : 'Install AnTaSync ${found.version}?',
      text: 'This downloads ${formatSize(found.size)}. $what\n\nYour files and settings stay as they are.',
      action: updates.byHand ? 'Download' : 'Install',
    );
    if (yes) await updates.install();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: updates,
    builder: (context, _) {
      final found = updates.available;
      if (found == null) return const SizedBox.shrink();
      return Card(
        child: ListTile(
          leading: const Icon(Icons.system_update_alt),
          title: Text('AnTaSync ${found.version} is available'),
          subtitle: switch (updates.step) {
            UpdateStep.downloading => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6,
              children: [
                Text('Downloading … ${(updates.progress * 100).round()} %'),
                LinearProgressIndicator(value: updates.progress),
              ],
            ),
            UpdateStep.installing => const Text('Installing …'),
            _ => Text(updates.error ?? 'You have ${updates.current}.'),
          },
          trailing: updates.busy
              ? null
              : FilledButton(
                  onPressed: () => _install(context, found),
                  child: Text(updates.byHand ? 'Download' : 'Install'),
                ),
        ),
      );
    },
  );
}

/// Shows the installed version, looks for a newer one, and sets whether that happens by itself.
class UpdateTiles extends StatelessWidget {
  const UpdateTiles({super.key, required this.updates});

  final Updates updates;

  Future<void> _check(BuildContext context) async {
    final messenger = ScaffoldMessenger.of(context);
    if (!await updates.check()) return;
    final found = updates.available;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(found == null ? 'AnTaSync is up to date.' : 'AnTaSync ${found.version} is available.')),
      );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: updates,
    builder: (context, _) {
      final installed = ListTile(
        leading: const Icon(Icons.info_outline),
        title: const Text('Installed version'),
        subtitle: Text(updates.current ?? '…'),
      );
      if (!updates.supported) return installed;
      final last = updates.lastCheck;
      return Column(
        children: [
          installed,
          ListTile(
            leading: const Icon(Icons.system_update_alt),
            title: const Text('Look for updates'),
            subtitle: Text(
              updates.step == UpdateStep.checking
                  ? 'Looking …'
                  // The card shows it if there is a newer version.
                  : updates.available == null && updates.error != null
                  ? updates.error!
                  : last == null
                  ? 'Not looked yet'
                  : 'Last looked ${formatTime(last)}',
            ),
            onTap: updates.busy ? null : () => _check(context),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.update),
            title: const Text('Look for updates automatically'),
            subtitle: const Text('Asks GitHub about twice a day. Nothing is installed without you.'),
            value: updates.automatic,
            onChanged: (value) => updates.automatic = value,
          ),
        ],
      );
    },
  );
}
