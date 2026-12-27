import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';

import 'controller.dart';
import 'messages.dart';

/// All files of the vault, deleted ones included.
class FilesPage extends StatefulWidget {
  const FilesPage({super.key, required this.controller, this.onlyDeleted = false});

  final AppController controller;
  final bool onlyDeleted;

  @override
  State<FilesPage> createState() => _FilesPageState();
}

class _FilesPageState extends State<FilesPage> {
  late List<Manifest> _files = widget.controller.vault!.knownFiles();
  String _filter = '';
  late bool _onlyDeleted = widget.onlyDeleted;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onSync);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onSync);
    super.dispose();
  }

  /// Counts the times that the files were loaded, so that a slow one does not replace a later one.
  int _loads = 0;

  Future<void> _onSync() async {
    final vault = widget.controller.vault;
    if (vault == null || widget.controller.status.phase != SyncPhase.idle) return;
    final load = ++_loads;
    final files = await vault.loadKnownFiles();
    if (mounted && load == _loads) setState(() => _files = files);
  }

  @override
  Widget build(BuildContext context) {
    final filter = _filter.toLowerCase();
    final shown = _files.where((f) => (!_onlyDeleted || f.deleted) && f.path.toLowerCase().contains(filter)).toList();
    return Scaffold(
      appBar: AppBar(title: const Text('Versions')),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: Row(
                spacing: 12,
                children: [
                  Expanded(
                    child: TextField(
                      decoration: const InputDecoration(prefixIcon: Icon(Icons.search), hintText: 'Search files'),
                      onChanged: (text) => setState(() => _filter = text),
                    ),
                  ),
                  FilterChip(
                    label: const Text('Deleted'),
                    selected: _onlyDeleted,
                    onSelected: (value) => setState(() => _onlyDeleted = value),
                  ),
                ],
              ),
            ),
            Expanded(
              child: shown.isEmpty
                  ? const Center(child: Text('No files'))
                  : ListView.builder(
                      itemCount: shown.length,
                      itemBuilder: (context, i) => ListTile(
                        leading: Icon(shown[i].deleted ? Icons.delete_outline : Icons.insert_drive_file_outlined),
                        title: Text(shown[i].path),
                        subtitle: Text(shown[i].deleted ? 'Deleted by ${shown[i].device}' : formatSize(shown[i].size)),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => HistoryPage(controller: widget.controller, path: shown[i].path),
                          ),
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The versions of one file.
class HistoryPage extends StatefulWidget {
  const HistoryPage({super.key, required this.controller, required this.path});

  final AppController controller;
  final String path;

  @override
  State<HistoryPage> createState() => _HistoryPageState();
}

class _HistoryPageState extends State<HistoryPage> {
  bool _busy = false;

  /// What this device knows as the current version. The server has a new one when it changes.
  late final ValueNotifier<String?> _current;

  @override
  void initState() {
    super.initState();
    _current = ValueNotifier(_known());
    widget.controller.addListener(_onSync);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onSync);
    _current.dispose();
    super.dispose();
  }

  String? _known() => widget.controller.vault!.knownFile(widget.path)?.toJson();

  void _onSync() {
    if (widget.controller.vault != null && widget.controller.status.phase == SyncPhase.idle) _current.value = _known();
  }

  Future<void> _restore(FileVersion version) async {
    setState(() => _busy = true);
    try {
      await widget.controller.vault!.restore(version);
      widget.controller.syncNow();
      if (mounted) showMessage(context, 'Restored');
    } on Exception catch (e) {
      if (mounted) showMessage(context, describeError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _setVersioned(bool versioned, VoidCallback reload) async {
    if (!versioned) {
      final yes = await confirm(
        context,
        title: 'Keep only the current version of this file?',
        text:
            'The server deletes the older versions of this file for good, and keeps no new ones. This saves room for '
            'files that change very often. It applies to all your devices.',
        action: 'Delete and stop keeping older versions',
      );
      if (!yes || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      await widget.controller.vault!.setVersioned(widget.path, versioned);
      if (!versioned) widget.controller.syncNow();
      if (mounted) reload();
    } on Exception catch (e) {
      if (mounted) showMessage(context, describeError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.path)),
    body: Loader(
      load: () => widget.controller.vault!.history(widget.path),
      news: _current,
      builder: (context, history, reload) => PageBody(
        children: [
          if (history.versioned case final versioned? when history.versions.isNotEmpty) ...[
            SwitchListTile(
              title: const Text('Keep older versions of this file on the server'),
              subtitle: const Text(
                'So that you can restore them. Turn this off for files that change very often, to save room.',
              ),
              value: versioned,
              onChanged: _busy ? null : (value) => _setVersioned(value, reload),
            ),
            const Divider(),
          ],
          for (final (i, version) in history.versions.indexed)
            ListTile(
              title: Text(formatTime(version.createdAt)),
              subtitle: Text(
                '${version.manifest.deleted ? 'Deleted' : formatSize(version.manifest.size)}, '
                '${version.manifest.device}${i == 0 ? ', current' : ''}',
              ),
              trailing: i == 0 || version.manifest.deleted
                  ? null
                  : TextButton(onPressed: _busy ? null : () => _restore(version), child: const Text('Restore')),
            ),
        ],
      ),
    ),
  );
}
