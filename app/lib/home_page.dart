import 'dart:async';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';

import 'controller.dart';
import 'desktop.dart';
import 'devices_page.dart';
import 'files_view.dart';
import 'folder_picker.dart';
import 'links.dart';
import 'messages.dart';
import 'recovery_page.dart';
import 'sharing_pages.dart';
import 'update_tiles.dart';
import 'versions_page.dart';

/// The app after the setup: files, devices, and the state of the sync with the settings.
class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.controller, this.links});

  final AppController controller;

  /// Links that open the app, which can be invitations to shared folders.
  final AppLinks? links;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  static const _status = 2;
  int _selected = 0;
  final _files = GlobalKey<FilesViewState>();
  late final _updates = widget.controller.updates;
  late final AppLifecycleListener _lifecycle;
  String? _announced;
  bool _covered = false;
  ScaffoldFeatureController<SnackBar, SnackBarClosedReason>? _message;

  @override
  void initState() {
    super.initState();
    widget.links?.addListener(_openLink);
    _updates.addListener(_announceUpdate);
    _lifecycle = AppLifecycleListener(onResume: _announceUpdate);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _openLink();
    });
  }

  @override
  void dispose() {
    widget.links?.removeListener(_openLink);
    _updates.removeListener(_announceUpdate);
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Also called when another page covers this one, or no longer does.
    _covered = !(ModalRoute.isCurrentOf(context) ?? true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_covered) _message?.close();
      _announceUpdate();
    });
  }

  /// Names each newer version once, as soon as this page can be seen.
  void _announceUpdate() {
    final version = _updates.available?.version;
    if (!mounted || _covered || version == null || version == _announced) return;
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    _announced = version;
    if (_selected == _status) return;
    final message = _message = ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('AnTaSync $version is available.'),
        duration: const Duration(seconds: 10),
        persist: false,
        action: SnackBarAction(
          label: 'Show',
          onPressed: () {
            if (mounted) setState(() => _selected = _status);
          },
        ),
      ),
    );
    unawaited(message.closed.then((_) => _message = null));
  }

  void _openLink() {
    if (!mounted) return;
    final link = widget.links?.take(FolderLink.tryParse);
    if (link == null) return;
    unawaited(
      Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => AcceptPage(controller: widget.controller, link: link),
        ),
      ),
    );
  }

  /// What waits for the user on the page with the state of the sync.
  int get _news =>
      widget.controller.status.issues.length +
      widget.controller.status.requests.length +
      (_updates.available == null ? 0 : 1);

  /// The sign of a page, with the number of news on it.
  Widget _icon(int page, IconData icon, {double? size}) => ListenableBuilder(
    listenable: Listenable.merge([widget.controller, _updates]),
    builder: (context, _) => Badge.count(
      count: _news,
      isLabelVisible: page == _status && _news > 0,
      child: Icon(icon, size: size),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    void select(int index) => setState(() => _selected = index);
    final page = switch (_selected) {
      0 => FilesView(key: _files, controller: controller, onShowStatus: () => select(_status)),
      1 => DevicesPage(vault: controller.vault!),
      _ => StatusView(controller: controller),
    };
    const destinations = [(Icons.folder_outlined, 'Files'), (Icons.devices, 'Devices'), (Icons.sync, 'Sync')];
    if (MediaQuery.sizeOf(context).width < 640) {
      return Scaffold(
        body: page,
        bottomNavigationBar: ColoredBox(
          color: Theme.of(context).colorScheme.surfaceContainer,
          child: SafeArea(
            top: false,
            child: Row(
              children: [
                Expanded(
                  child: NavigationBar(
                    elevation: 0,
                    selectedIndex: _selected,
                    onDestinationSelected: select,
                    destinations: [
                      for (final (i, (icon, label)) in destinations.indexed)
                        NavigationDestination(icon: _icon(i, icon), label: label),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(right: 16),
                  child: FloatingActionButton(
                    tooltip: 'Add',
                    elevation: 0,
                    backgroundColor: Theme.of(context).colorScheme.primary,
                    foregroundColor: Theme.of(context).colorScheme.onPrimary,
                    onPressed: () {
                      select(0);
                      // The files may only come on the screen now.
                      WidgetsBinding.instance.addPostFrameCallback((_) => _files.currentState?.add());
                    },
                    child: const Icon(Icons.add),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    return Scaffold(
      body: SafeArea(
        child: Row(
          children: [
            if (isDesktop)
              _Sidebar(
                destinations: [
                  for (final (i, (icon, label)) in destinations.indexed) (_icon(i, icon, size: 20), label),
                ],
                selected: _selected,
                onSelected: select,
              )
            else
              NavigationRail(
                selectedIndex: _selected,
                onDestinationSelected: select,
                labelType: NavigationRailLabelType.all,
                destinations: [
                  for (final (i, (icon, label)) in destinations.indexed)
                    NavigationRailDestination(icon: _icon(i, icon), label: Text(label)),
                ],
              ),
            const VerticalDivider(width: 1),
            Expanded(child: page),
          ],
        ),
      ),
    );
  }
}

/// The list at the side that file managers and settings have on the desktop.
class _Sidebar extends StatelessWidget {
  const _Sidebar({required this.destinations, required this.selected, required this.onSelected});

  final List<(Widget, String)> destinations;
  final int selected;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surfaceContainer,
      child: SizedBox(
        width: 200,
        child: ListView(
          padding: const EdgeInsets.all(8),
          children: [
            for (final (i, (icon, label)) in destinations.indexed)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: ListTile(
                  dense: true,
                  leading: icon,
                  title: Text(label, style: Theme.of(context).textTheme.bodyMedium),
                  selected: i == selected,
                  selectedTileColor: colors.secondaryContainer,
                  shape: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(6))),
                  onTap: () => onSelected(i),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The state of the sync, and everything there is to set.
class StatusView extends StatelessWidget {
  const StatusView({super.key, required this.controller});

  final AppController controller;

  void _open(BuildContext context, Widget page) =>
      Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));

  Future<void> _changeFolder(BuildContext context) async {
    final folder = await pickFolder(context, controller.vault!.config.folder);
    if (folder == null || folder == controller.vault!.config.folder || !context.mounted) return;
    // Moving would mix the files with others, so it is only offered for an empty folder.
    final empty = Vault.isEmptyFolder(folder);
    final move = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Sync this folder?'),
        content: Text(
          '$folder\n\n${empty ? 'You can move your files there. Or leave them where they are: AnTaSync then downloads '
                    'them again into the new folder, and no longer syncs the old one.' : 'The files in it are merged with your vault and sent to your other devices. The old folder stays '
                    'as it is, but is no longer synced.'}',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          if (empty)
            OutlinedButton(onPressed: () => Navigator.pop(context, false), child: const Text('Download again')),
          FilledButton(
            onPressed: () => Navigator.pop(context, empty),
            child: Text(empty ? 'Move files' : 'Sync this folder'),
          ),
        ],
      ),
    );
    if (move == null) return;
    try {
      await controller.changeFolder(folder, move: move);
    } on FileSystemException {
      if (context.mounted) {
        showMessage(context, 'The files could not be moved there, for example because it is another drive.');
      }
    } on Exception catch (e) {
      if (context.mounted) showMessage(context, describeError(e));
    }
  }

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

  Future<void> _deleteServerData(BuildContext context) async {
    final yes = await showDialog<bool>(context: context, builder: (_) => const _DeleteServerDataDialog());
    if (yes != true || !context.mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      await controller.deleteServerData();
      messenger.showSnackBar(const SnackBar(content: Text('Your data on the server is deleted.')));
    } on Exception catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('Not deleted. ${describeError(e)}')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final vault = controller.vault!;
    final status = controller.status;
    return Scaffold(
      appBar: AppBar(title: const Text('Sync')),
      body: PageBody(
        children: [
          _StatusCard(controller: controller),
          UpdateCard(updates: controller.updates),
          for (final path in status.requests)
            Card(
              child: ListTile(
                leading: const Icon(Icons.person_add_alt),
                title: Text('Someone wants to get into “$path”'),
                onTap: () => openSharedFolder(context, controller, path),
              ),
            ),
          if (status.issues.isNotEmpty) _IssuesCard(status.issues),
          const SizedBox(height: 8),
          ListTile(
            leading: const Icon(Icons.folder_outlined),
            title: const Text('Folder'),
            subtitle: Text(vault.config.folder),
            trailing: TextButton(onPressed: () => _changeFolder(context), child: const Text('Change')),
          ),
          ListTile(
            leading: const Icon(Icons.history),
            title: const Text('Versions'),
            subtitle: const Text('Bring back older and deleted files'),
            onTap: () => _open(context, FilesPage(controller: controller)),
          ),
          ListTile(
            leading: const Icon(Icons.folder_shared_outlined),
            title: const Text('Shared folders'),
            subtitle: const Text('Work on files together with others'),
            onTap: () => _open(context, SharedFoldersPage(controller: controller)),
          ),
          _StorageTile(vault: vault, lastSync: status.lastSync, onRoomMade: controller.syncNow),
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
            leading: const Icon(Icons.brightness_6_outlined),
            title: const Text('Appearance'),
            trailing: DropdownButton<ThemeMode>(
              value: controller.themeMode,
              onChanged: (mode) => controller.themeMode = mode!,
              items: const [
                DropdownMenuItem(value: ThemeMode.system, child: Text('Like the system')),
                DropdownMenuItem(value: ThemeMode.light, child: Text('Light')),
                DropdownMenuItem(value: ThemeMode.dark, child: Text('Dark')),
              ],
            ),
          ),
          if (isDesktop)
            ListTile(
              leading: const Icon(Icons.palette_outlined),
              title: Text(Platform.isMacOS ? 'Icon in the menu bar' : 'Icon in the tray'),
              subtitle: const Text('White suits dark bars, black suits light ones'),
              trailing: DropdownButton<TrayIconStyle>(
                value: controller.trayIconStyle,
                onChanged: (style) => controller.trayIconStyle = style!,
                items: [
                  for (final style in TrayIconStyle.values)
                    DropdownMenuItem(
                      value: style,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 12,
                        children: [_TrayIconPreview(style), Text(style.label)],
                      ),
                    ),
                ],
              ),
            ),
          UpdateTiles(updates: controller.updates),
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
          ListTile(
            leading: const Icon(Icons.delete_forever_outlined),
            title: const Text('Delete all data on the server'),
            subtitle: const Text('For all devices. The files in your folders stay.'),
            onTap: () => _deleteServerData(context),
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

/// The tray icon on a bar that it suits.
class _TrayIconPreview extends StatelessWidget {
  const _TrayIconPreview(this.style);

  final TrayIconStyle style;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: switch (style) {
          TrayIconStyle.color => null,
          TrayIconStyle.white => const Color(0xFF2B2B2B),
          TrayIconStyle.black => const Color(0xFFE8E8E8),
        },
        borderRadius: BorderRadius.circular(6),
      ),
      child: Image.asset(
        'assets/tray/${style.image('ok')}.png',
        width: 20,
        height: 20,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
      ),
    );
  }
}

/// Asks to type a word, because there is no way back.
class _DeleteServerDataDialog extends StatefulWidget {
  const _DeleteServerDataDialog();

  @override
  State<_DeleteServerDataDialog> createState() => _DeleteServerDataDialogState();
}

class _DeleteServerDataDialogState extends State<_DeleteServerDataDialog> {
  static const _word = 'DELETE';
  bool _confirmed = false;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      title: const Text('Delete all data on the server?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 16,
        children: [
          const Text(
            'All files, older versions, deleted files and devices of your vault are erased on the server at once. '
            'This cannot be undone, not even with the recovery key.\n\n'
            'The files in the synced folders stay on every device, but are no longer synced. That also goes for the '
            'folders you share with others.',
          ),
          TextField(
            autofocus: true,
            autocorrect: false,
            decoration: const InputDecoration(labelText: 'Type $_word to confirm'),
            onChanged: (text) => setState(() => _confirmed = text.trim() == _word),
          ),
        ],
      ),
      scrollable: true,
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        FilledButton(
          style: _confirmed
              ? ButtonStyle(
                  backgroundColor: WidgetStatePropertyAll(colors.error),
                  foregroundColor: WidgetStatePropertyAll(colors.onError),
                )
              : null,
          onPressed: _confirmed ? () => Navigator.pop(context, true) : null,
          child: const Text('Delete everything'),
        ),
      ],
    );
  }
}

/// What the vault takes up on the server, and a way to make room.
class _StorageTile extends StatefulWidget {
  const _StorageTile({required this.vault, required this.lastSync, required this.onRoomMade});

  final Vault vault;
  final DateTime? lastSync;

  /// What did not fit may do so now.
  final VoidCallback onRoomMade;

  @override
  State<_StorageTile> createState() => _StorageTileState();
}

class _StorageTileState extends State<_StorageTile> {
  StorageUsage? _usage;
  String? _error;
  bool _deleting = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_StorageTile old) {
    super.didUpdateWidget(old);
    if (old.lastSync != widget.lastSync || old.vault != widget.vault) _load();
  }

  Future<void> _load() async {
    try {
      final usage = await widget.vault.usage();
      if (mounted) setState(() => _usage = usage);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.status == 404 ? 'Update the server to see this.' : describeError(e));
    } on Exception catch (e) {
      if (mounted) setState(() => _error = describeError(e));
    }
  }

  Future<void> _deleteOldVersions(int bytes) async {
    final yes = await confirm(
      context,
      title: 'Delete older versions?',
      text:
          'This makes ${formatSize(bytes)} of room on the server. Older versions and deleted files can then no longer '
          'be restored, on any device. Your current files stay.',
      action: 'Delete',
    );
    if (!yes || !mounted) return;
    setState(() => _deleting = true);
    try {
      await widget.vault.deleteOldVersions();
      widget.onRoomMade();
    } on Exception catch (e) {
      if (mounted) showMessage(context, describeError(e));
    }
    await _load();
    if (mounted) setState(() => _deleting = false);
  }

  @override
  Widget build(BuildContext context) {
    final usage = _usage;
    final limit = usage?.limit;
    return ListTile(
      leading: const Icon(Icons.cloud_outlined),
      title: const Text('Storage on the server'),
      subtitle: usage == null
          ? Text(_error ?? '…')
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6,
              children: [
                Text(
                  '${formatSize(usage.used)}${limit == null ? '' : ' of ${formatSize(limit)}'} used'
                  '${usage.old == 0 ? '' : ', ${formatSize(usage.old)} of it by older versions and deleted files'}',
                ),
                if (limit != null) LinearProgressIndicator(value: (usage.used / limit).clamp(0, 1)),
              ],
            ),
      trailing: usage == null || usage.old == 0
          ? null
          : TextButton(
              onPressed: _deleting ? null : () => _deleteOldVersions(usage.old),
              child: const Text('Make room'),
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
                Icon(statusIcon(status), size: 32),
                Expanded(child: Text(statusTitle(status), style: theme.textTheme.titleLarge)),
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

  String _problemText(SyncStatus status) => switch (status.problem) {
    SyncProblem.signedOut => 'This device was removed from the vault. The files in the folder are still there.',
    SyncProblem.notApproved =>
      'The operator of the server has to approve you first. Name them your vault: ${status.detail}. Syncing starts by '
          'itself a few minutes after that, or at once with “Sync now”.',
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
