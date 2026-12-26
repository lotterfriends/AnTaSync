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
  late final List<Manifest> _files = widget.controller.vault!.knownFiles();
  String _filter = '';
  late bool _onlyDeleted = widget.onlyDeleted;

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

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.path)),
    body: Loader(
      load: () => widget.controller.vault!.history(widget.path),
      builder: (context, versions, _) => PageBody(
        children: [
          for (final (i, version) in versions.indexed)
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
