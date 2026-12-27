import 'dart:async';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'controller.dart';
import 'desktop.dart';
import 'folder_picker.dart';
import 'messages.dart';
import 'sharing_pages.dart';
import 'text_page.dart';
import 'versions_page.dart';

enum _Action { open, share, versions, rename, move, delete }

/// Browses and manages the synced folder.
class FilesView extends StatefulWidget {
  const FilesView({super.key, required this.controller, required this.onShowStatus});

  final AppController controller;
  final VoidCallback onShowStatus;

  @override
  State<FilesView> createState() => _FilesViewState();
}

class _FilesViewState extends State<FilesView> {
  String _dir = '';
  List<FolderEntry> _entries = const [];

  /// Whether the open folder is shared, or in a shared one.
  bool _inShared = false;
  String? _error;
  StreamSubscription<FileSystemEvent>? _watch;
  Timer? _reload;
  late String _root = _files.absolute('');

  FileManager get _files => widget.controller.vault!.files;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onSync);
    _open('');
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onSync);
    _reload?.cancel();
    unawaited(_watch?.cancel());
    super.dispose();
  }

  void _onSync() {
    if (widget.controller.vault == null) return;
    if (_files.absolute('') != _root) {
      _root = _files.absolute('');
      _open('');
    } else {
      _scheduleReload();
    }
  }

  void _scheduleReload() {
    // During a sync the news come in fast. One look at the end of each burst is enough.
    if (_reload?.isActive ?? false) return;
    _reload = Timer(const Duration(milliseconds: 300), _load);
  }

  void _open(String dir) {
    _dir = dir;
    unawaited(_watch?.cancel());
    _watch = null;
    _load();
  }

  void _load() {
    if (!mounted || widget.controller.vault == null) return;
    // The folder may be gone, together with the ones above it.
    while (_dir.isNotEmpty && !Directory(_files.absolute(_dir)).existsSync() && _files.list(_dir).isEmpty) {
      _dir = _parent(_dir);
      unawaited(_watch?.cancel());
      _watch = null;
    }
    setState(() {
      try {
        _entries = _files.list(_dir);
        _inShared = _files.isInShared(_dir);
        _error = null;
        final folder = Directory(_files.absolute(_dir));
        if (_watch == null && folder.existsSync()) {
          _watch = folder.watch().listen((_) => _scheduleReload(), onError: (Object _) => _watch = null);
        }
      } on FileSystemException {
        _entries = const [];
        _error = 'This folder cannot be read.';
      }
    });
  }

  static String _parent(String path) => path.contains('/') ? p.posix.dirname(path) : '';

  Future<void> _run(FutureOr<void> Function() operation) async {
    try {
      await operation();
    } on Exception catch (e) {
      if (mounted) showMessage(context, describeError(e));
    }
    _load();
  }

  Future<void> _createFolder() async {
    final name = await askForName(context, title: 'New folder', action: 'Create');
    if (name != null) await _run(() => _files.createFolder(_dir, name));
  }

  Future<void> _addFiles() async {
    final picked = await openFiles();
    if (picked.isEmpty) return;
    await _run(() async {
      for (final file in picked) {
        await _files.import(file.path, _dir);
      }
    });
  }

  Future<void> _act(_Action action, FolderEntry entry) async {
    final name = p.posix.basename(entry.path);
    switch (action) {
      case _Action.open:
        await _run(() => openWithSystem(_files.absolute(entry.path)));
      case _Action.share:
        await (entry.shared ? openSharedFolder : shareFolder)(context, widget.controller, entry.path);
        _load();
      case _Action.versions:
        await Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => HistoryPage(controller: widget.controller, path: entry.path),
          ),
        );
      case _Action.rename:
        final next = await askForName(context, title: 'Rename', action: 'Rename', initial: name);
        if (next != null) await _run(() => _files.move(entry.path, _dir, next));
      case _Action.move:
        final target = await pickFolder(context, _files.absolute(_dir), root: _root);
        if (target == null) return;
        final relative = p.relative(target, from: _root);
        final dir = relative == '.' ? '' : p.split(relative).join('/');
        await _run(() => _files.move(entry.path, dir, name));
      case _Action.delete:
        final yes = await confirm(
          context,
          title: 'Delete $name?',
          text:
              'This deletes ${entry.isFolder ? 'the folder and everything in it' : 'the file'} on all your devices'
              '${_files.isInShared(entry.path) ? ', and for everyone in this shared folder' : ''}. '
              'The server keeps deleted files for a while, so you can bring them back under “Deleted files”.',
          action: 'Delete',
        );
        if (yes) await _run(() => _files.delete(entry.path));
    }
  }

  /// Texts open in the app, everything else with the app that the system has chosen for it.
  Future<void> _preview(FolderEntry entry) async {
    if (!isText(entry.path) || entry.size > maxTextSize) return _act(_Action.open, entry);
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => TextPage(controller: widget.controller, path: entry.path),
      ),
    );
    _load();
  }

  void _tap(FolderEntry entry) {
    if (entry.isFolder) {
      _open(entry.path);
    } else if (entry.state == EntryState.remoteOnly) {
      showMessage(context, 'This file has not arrived on this device yet.');
    } else {
      unawaited(_preview(entry));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Files'),
      actions: [
        IconButton(tooltip: 'New folder', icon: const Icon(Icons.create_new_folder_outlined), onPressed: _createFolder),
        if (isDesktop) ...[
          IconButton(tooltip: 'Add files', icon: const Icon(Icons.note_add_outlined), onPressed: _addFiles),
          IconButton(
            tooltip: 'Show in the file manager',
            icon: const Icon(Icons.open_in_new),
            onPressed: () => _run(() => openWithSystem(_files.absolute(_dir))),
          ),
        ],
        IconButton(
          tooltip: 'Deleted files',
          icon: const Icon(Icons.restore_from_trash_outlined),
          onPressed: () => Navigator.push(
            context,
            MaterialPageRoute<void>(builder: (_) => FilesPage(controller: widget.controller, onlyDeleted: true)),
          ),
        ),
        const SizedBox(width: 8),
      ],
    ),
    body: Column(
      children: [
        _StatusLine(controller: widget.controller, onTap: widget.onShowStatus),
        _Breadcrumbs(root: p.basename(_root), dir: _dir, onOpen: _open),
        const Divider(height: 1),
        Expanded(
          child: _error != null || _entries.isEmpty
              ? Center(child: Text(_error ?? 'This folder is empty.'))
              : ListView.builder(
                  itemCount: _entries.length,
                  itemBuilder: (context, i) => _EntryTile(
                    entry: _entries[i],
                    canShare: _entries[i].isFolder && !_inShared,
                    onTap: () => _tap(_entries[i]),
                    onAction: (action) => _act(action, _entries[i]),
                  ),
                ),
        ),
      ],
    ),
  );
}

class _EntryTile extends StatelessWidget {
  const _EntryTile({required this.entry, required this.canShare, required this.onTap, required this.onAction});

  final FolderEntry entry;
  final bool canShare;
  final VoidCallback onTap;
  final void Function(_Action) onAction;

  @override
  Widget build(BuildContext context) {
    final here = entry.state != EntryState.remoteOnly;
    final colors = Theme.of(context).colorScheme;
    final (stateIcon, stateText) = switch (entry.state) {
      EntryState.synced => (Icons.cloud_done_outlined, 'Synced'),
      EntryState.pending => (Icons.sync, 'Waiting to be synced'),
      EntryState.remoteOnly => (Icons.cloud_download_outlined, 'Not on this device yet'),
    };
    return ListTile(
      leading: Icon(
        entry.shared
            ? Icons.folder_shared
            : entry.isFolder
            ? Icons.folder
            : Icons.insert_drive_file_outlined,
        color: colors.primary,
      ),
      title: Text(p.posix.basename(entry.path), overflow: TextOverflow.ellipsis),
      subtitle: entry.modified == null ? null : Text('${formatSize(entry.size)}, ${formatTime(entry.modified!)}'),
      onTap: onTap,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!entry.isFolder || !here)
            Tooltip(
              message: stateText,
              child: Icon(stateIcon, size: 20, color: colors.onSurfaceVariant),
            ),
          PopupMenuButton<_Action>(
            tooltip: 'Actions',
            enabled: here || !entry.isFolder,
            onSelected: onAction,
            itemBuilder: (_) => [
              if (here && (isDesktop || !entry.isFolder))
                PopupMenuItem(value: _Action.open, child: Text(isText(entry.path) ? 'Open in another app' : 'Open')),
              if (here && canShare)
                PopupMenuItem(value: _Action.share, child: Text(entry.shared ? 'Shared with …' : 'Share')),
              if (!entry.isFolder) const PopupMenuItem(value: _Action.versions, child: Text('Versions')),
              if (here) ...[
                const PopupMenuItem(value: _Action.rename, child: Text('Rename')),
                const PopupMenuItem(value: _Action.move, child: Text('Move')),
                if (!entry.shared) const PopupMenuItem(value: _Action.delete, child: Text('Delete')),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

class _Breadcrumbs extends StatelessWidget {
  const _Breadcrumbs({required this.root, required this.dir, required this.onOpen});

  final String root;
  final String dir;
  final void Function(String) onOpen;

  @override
  Widget build(BuildContext context) {
    final parts = dir.isEmpty ? const <String>[] : dir.split('/');
    return Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        reverse: true,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          children: [
            TextButton.icon(onPressed: () => onOpen(''), icon: const Icon(Icons.home_outlined), label: Text(root)),
            for (final (i, part) in parts.indexed) ...[
              const Icon(Icons.chevron_right, size: 20),
              TextButton(onPressed: () => onOpen(parts.take(i + 1).join('/')), child: Text(part)),
            ],
          ],
        ),
      ),
    );
  }
}

/// The state of the sync in one line. Leads to the details.
class _StatusLine extends StatelessWidget {
  const _StatusLine({required this.controller, required this.onTap});

  final AppController controller;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final status = controller.status;
      final colors = Theme.of(context).colorScheme;
      final attention = status.phase == SyncPhase.needsAttention;
      final foreground = attention ? colors.onErrorContainer : colors.onSecondaryContainer;
      return Material(
        color: attention ? colors.errorContainer : colors.secondaryContainer,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Row(
              spacing: 12,
              children: [
                Icon(statusIcon(status), size: 20, color: foreground),
                Expanded(
                  child: Text(statusTitle(status), style: TextStyle(color: foreground)),
                ),
                Icon(Icons.chevron_right, size: 20, color: foreground),
              ],
            ),
          ),
        ),
      );
    },
  );
}
