import 'dart:async';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'controller.dart';
import 'desktop.dart';
import 'file_icons.dart';
import 'folder_picker.dart';
import 'messages.dart';
import 'shares_page.dart';
import 'sharing_pages.dart';
import 'text_page.dart';
import 'versions_page.dart';

enum _Action { open, link, share, versions, rename, move, delete }

/// Browses and manages the synced folder.
class FilesView extends StatefulWidget {
  const FilesView({super.key, required this.controller, required this.onShowStatus});

  final AppController controller;
  final VoidCallback onShowStatus;

  @override
  State<FilesView> createState() => FilesViewState();
}

class FilesViewState extends State<FilesView> {
  String _dir = '';
  List<FolderEntry> _entries = const [];
  String? _error;
  StreamSubscription<FileSystemEvent>? _watch;
  Timer? _reload;

  final _query = TextEditingController();
  Timer? _searching;
  bool _isSearching = false;
  bool _searchAgain = false;

  /// The results of the search. Null without one.
  List<FolderEntry>? _found;

  /// The paths of what is selected. Null while nothing can be selected.
  Set<String>? _selected;

  late String _root = _files.absolute('');

  FileManager get _files => widget.controller.vault!.files;

  List<FolderEntry> get _shown {
    final order = widget.controller.fileOrder;
    final direction = widget.controller.fileOrderReversed ? -1 : 1;
    // The entries come sorted by name, which decides where the order does not.
    final byName = _found ?? _entries;
    final position = {for (final (i, entry) in byName.indexed) entry: i};
    return [...byName]..sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      final result = switch (order) {
        FileOrder.name => 0,
        FileOrder.changed => (a.modified ?? _never).compareTo(b.modified ?? _never),
        FileOrder.size => a.size.compareTo(b.size),
      };
      return direction * (result == 0 ? position[a]!.compareTo(position[b]!) : result);
    });
  }

  static final _never = DateTime(0);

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
    _searching?.cancel();
    _query.dispose();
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
    _searching?.cancel();
    _query.clear();
    _found = _selected = null;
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
        _error = null;
        final folder = Directory(_files.absolute(_dir));
        if (_watch == null && folder.existsSync()) {
          _watch = folder.watch().listen((_) => _scheduleReload(), onError: (Object _) => _watch = null);
        }
      } on FileSystemException {
        _entries = const [];
        _error = 'This folder cannot be read.';
      }
      if (_found == null) _keepSelected();
    });
    if (_found != null) unawaited(_search());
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
    // The user may open another folder in the meantime.
    final dir = _dir;
    await _run(() => pickFiles((path) => _files.import(path, dir)));
  }

  Future<void> _act(_Action action, FolderEntry entry) async {
    final name = p.posix.basename(entry.path);
    switch (action) {
      case _Action.open:
        await _run(() => openWithSystem(_files.absolute(entry.path)));
      case _Action.share:
        await (entry.shared ? openSharedFolder : shareFolder)(context, widget.controller, entry.path);
        _load();
      case _Action.link:
        await showDialog<void>(
          context: context,
          builder: (_) => ShareDialog(vault: widget.controller.vault!, entry: entry),
        );
      case _Action.versions:
        await Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => HistoryPage(controller: widget.controller, path: entry.path),
          ),
        );
      case _Action.rename:
        final next = await askForName(context, title: 'Rename', action: 'Rename', initial: name);
        if (next != null) await _run(() => _files.move(entry.path, _parent(entry.path), next));
      case _Action.move:
        final dir = await _pickTarget();
        if (dir != null) await _run(() => _files.move(entry.path, dir, name));
      case _Action.delete:
        final what = entry.isFolder ? 'the folder and everything in it' : 'the file';
        if (await _confirmDeletion(name, what, [entry.path])) await _run(() => _files.delete(entry.path));
    }
  }

  Future<String?> _pickTarget() async {
    final target = await pickFolder(context, _files.absolute(_dir), root: _root);
    if (target == null) return null;
    final relative = p.relative(target, from: _root);
    return relative == '.' ? '' : p.split(relative).join('/');
  }

  Future<bool> _confirmDeletion(String name, String what, Iterable<String> paths) => confirm(
    context,
    title: 'Delete $name?',
    text:
        'This deletes $what on all your devices'
        '${paths.any(_files.isInShared) ? ', and for everyone in the shared folder' : ''}. '
        'The server keeps deleted files for a while, so you can bring them back under “Deleted files”.',
    action: 'Delete',
  );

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

  void _show(Widget page) => unawaited(Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page)));

  // --- Searching and selecting ---

  void _onQuery(String text) {
    _searching?.cancel();
    if (text.trim().isEmpty) return _endSearch();
    _searching = Timer(const Duration(milliseconds: 250), _search);
  }

  /// One search at a time, because each looks at all files. What comes in the meantime leads to another one.
  Future<void> _search() async {
    _searchAgain = true;
    if (_isSearching) return;
    _isSearching = true;
    try {
      while (_searchAgain && mounted && widget.controller.vault != null) {
        _searchAgain = false;
        final query = _query.text.trim();
        if (query.isEmpty) return;
        final found = await _files.search(query);
        // The user went on typing, or has ended the search.
        if (!mounted || _query.text.trim() != query) continue;
        setState(() {
          _found = found;
          _keepSelected();
        });
      }
    } finally {
      _isSearching = false;
    }
  }

  void _endSearch() {
    _searching?.cancel();
    _query.clear();
    setState(() {
      _found = null;
      _selected = null;
    });
  }

  /// What is gone cannot stay selected.
  void _keepSelected() => _selected?.retainAll({for (final entry in _shown) entry.path});

  void _toggle(FolderEntry entry) {
    if (entry.state == EntryState.remoteOnly) return;
    setState(() {
      final selected = _selected ??= {};
      if (!selected.remove(entry.path)) selected.add(entry.path);
    });
  }

  void _selectAll() => setState(() {
    final all = {
      for (final entry in _shown)
        if (entry.state != EntryState.remoteOnly) entry.path,
    };
    _selected = _selected!.length == all.length ? {} : all;
  });

  /// Carries out [operation] for everything selected. What fails stays selected.
  Future<void> _forSelected(void Function(String path) operation) async {
    final selected = {...?_selected};
    final failed = <String, Exception>{};
    for (final path in selected) {
      // Goes along with the folder it is in.
      if (withParents(path).skip(1).any(selected.contains)) continue;
      try {
        operation(path);
      } on Exception catch (e) {
        failed[path] = e;
      }
    }
    _selected = failed.isEmpty ? null : {...failed.keys};
    if (failed.entries.firstOrNull case MapEntry(key: final path, value: final error)?) {
      final others = failed.length == 1 ? '' : ' (and ${failed.length - 1} more)';
      showMessage(context, '${p.posix.basename(path)}$others: ${describeError(error)}');
    }
    _load();
  }

  Future<void> _moveSelected() async {
    final dir = await _pickTarget();
    if (dir != null) await _forSelected((path) => _files.move(path, dir, p.posix.basename(path)));
  }

  Future<void> _deleteSelected() async {
    final count = _selected!.length;
    if (await _confirmDeletion(
      count == 1 ? '1 item' : '$count items',
      'them, with everything in the folders,',
      _selected!,
    )) {
      await _forSelected(_files.delete);
    }
  }

  // --- What is on the screen ---

  /// What to add, for the plus button.
  Future<void> add() async {
    final action = await showModalBottomSheet<VoidCallback>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (icon, label, action) in [
              (Icons.upload_file, 'Upload files', _addFiles),
              (Icons.create_new_folder_outlined, 'New folder', _createFolder),
            ])
              ListTile(leading: Icon(icon), title: Text(label), onTap: () => Navigator.pop(context, action)),
          ],
        ),
      ),
    );
    action?.call();
  }

  /// The back button leaves the selection, then the search, then the folder.
  void _back() {
    if (_selected != null) {
      setState(() => _selected = null);
    } else if (_found != null) {
      _endSearch();
    } else {
      _open(_parent(_dir));
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final isNarrow = MediaQuery.sizeOf(context).width < 640;
    final entries = _shown;
    final files = _files;
    final selected = _selected;
    final empty = _error ?? (_found != null ? 'Nothing found.' : 'This folder is empty.');
    return PopScope(
      canPop: selected == null && _found == null && _dir.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              selected == null ? _buildHeader(context) : _buildSelectionHeader(context, selected),
              if (controller.status.phase == SyncPhase.needsAttention)
                _StatusLine(controller: controller, onTap: widget.onShowStatus),
              if (!isNarrow && _found == null) _Breadcrumbs(root: p.basename(_root), dir: _dir, onOpen: _open),
              Expanded(
                child: Stack(
                  children: [
                    CustomScrollView(
                      slivers: [
                        if (_found == null && selected == null) SliverToBoxAdapter(child: _buildButtons()),
                        SliverToBoxAdapter(child: _buildOrder(context)),
                        const SliverToBoxAdapter(child: Divider(height: 1)),
                        if (entries.isEmpty)
                          SliverFillRemaining(hasScrollBody: false, child: Center(child: Text(empty)))
                        else if (controller.showsGrid)
                          SliverPadding(
                            padding: const EdgeInsets.all(12),
                            sliver: SliverGrid.builder(
                              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 180,
                                mainAxisExtent: 172,
                                mainAxisSpacing: 8,
                                crossAxisSpacing: 8,
                              ),
                              itemCount: entries.length,
                              itemBuilder: (_, i) => _buildEntry(files, entries[i], isGrid: true),
                            ),
                          )
                        else
                          SliverList.builder(
                            itemCount: entries.length,
                            itemBuilder: (_, i) => _buildEntry(files, entries[i], isGrid: false),
                          ),
                        // So that the last ones are not behind the search.
                        const SliverToBoxAdapter(child: SizedBox(height: 88)),
                      ],
                    ),
                    Align(
                      alignment: Alignment.bottomCenter,
                      child: SafeArea(
                        top: false,
                        minimum: const EdgeInsets.all(12),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 560),
                          child: selected == null ? _buildSearch(context) : _buildSelectionBar(context, selected),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final status = widget.controller.status;
    final title = _found != null
        ? 'Search'
        : _dir.isEmpty
        ? 'AnTaSync'
        : p.posix.basename(_dir);
    return _Header(
      leading: _dir.isEmpty && _found == null
          ? null
          : IconButton(tooltip: 'Back', icon: const Icon(Icons.arrow_back), onPressed: _back),
      title: title,
      actions: [
        IconButton(tooltip: statusTitle(status), icon: Icon(statusIcon(status)), onPressed: widget.onShowStatus),
        IconButton(
          tooltip: 'Select',
          icon: const Icon(Icons.check_box_outlined),
          onPressed: _shown.isEmpty ? null : () => setState(() => _selected = {}),
        ),
      ],
    );
  }

  Widget _buildSelectionHeader(BuildContext context, Set<String> selected) => _Header(
    leading: IconButton(tooltip: 'Stop selecting', icon: const Icon(Icons.close), onPressed: _back),
    title: '${selected.length} selected',
    actions: [IconButton(tooltip: 'Select all', icon: const Icon(Icons.select_all), onPressed: _selectAll)],
  );

  Widget _buildButtons() => SingleChildScrollView(
    scrollDirection: Axis.horizontal,
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
    child: Row(
      spacing: 8,
      children: [
        _QuickButton(icon: Icons.upload_file, label: 'Upload', onPressed: _addFiles),
        _QuickButton(icon: Icons.create_new_folder_outlined, label: 'Folder', onPressed: _createFolder),
        _QuickButton(
          icon: Icons.link,
          label: 'Links',
          onPressed: () => _show(SharesPage(vault: widget.controller.vault!)),
        ),
        _QuickButton(
          icon: Icons.restore_from_trash_outlined,
          label: 'Deleted files',
          onPressed: () => _show(FilesPage(controller: widget.controller, onlyDeleted: true)),
        ),
        if (isDesktop)
          _QuickButton(
            icon: Icons.open_in_new,
            label: 'File manager',
            onPressed: () => _run(() => openWithSystem(_files.absolute(_dir))),
          ),
      ],
    ),
  );

  Widget _buildOrder(BuildContext context) {
    final controller = widget.controller;
    final (order, isReversed) = (controller.fileOrder, controller.fileOrderReversed);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 8, 0),
      child: Row(
        children: [
          PopupMenuButton<FileOrder>(
            tooltip: 'Sort',
            onSelected: (next) => controller.setFileOrder(next, reversed: next == order && !isReversed),
            itemBuilder: (_) => [
              for (final value in FileOrder.values)
                CheckedPopupMenuItem(value: value, checked: value == order, child: Text(value.label)),
            ],
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(
                spacing: 6,
                children: [
                  Text(order.label, style: Theme.of(context).textTheme.titleSmall),
                  Icon(isReversed ? Icons.arrow_downward : Icons.arrow_upward, size: 20),
                ],
              ),
            ),
          ),
          const Spacer(),
          IconButton(
            tooltip: controller.showsGrid ? 'Show as a list' : 'Show as a grid',
            icon: Icon(controller.showsGrid ? Icons.view_agenda_outlined : Icons.grid_view),
            onPressed: () => controller.showsGrid = !controller.showsGrid,
          ),
        ],
      ),
    );
  }

  Widget _buildEntry(FileManager files, FolderEntry entry, {required bool isGrid}) => _EntryTile(
    key: ValueKey(entry.path),
    entry: entry,
    file: files.absolute(entry.path),
    folder: _found == null ? null : _parent(entry.path),
    canLink: files.canLink(entry.path),
    canShare: entry.isFolder && (entry.shared || !files.isInShared(entry.path)),
    isGrid: isGrid,
    isSelected: _selected?.contains(entry.path),
    onTap: () => _selected == null ? _tap(entry) : _toggle(entry),
    onLongPress: () => _toggle(entry),
    onAction: (action) => _act(action, entry),
  );

  Widget _buildSearch(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SearchBar(
      controller: _query,
      hintText: 'Search your files',
      elevation: const WidgetStatePropertyAll(2),
      backgroundColor: WidgetStatePropertyAll(colors.surfaceContainerHigh),
      side: WidgetStatePropertyAll(BorderSide(color: colors.outlineVariant)),
      padding: const WidgetStatePropertyAll(EdgeInsets.only(left: 16, right: 4)),
      leading: const Icon(Icons.search),
      trailing: [
        if (_found != null) IconButton(tooltip: 'End the search', icon: const Icon(Icons.close), onPressed: _endSearch),
      ],
      onChanged: _onQuery,
    );
  }

  Widget _buildSelectionBar(BuildContext context, Set<String> selected) {
    final isEmpty = selected.isEmpty;
    return Material(
      elevation: 2,
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      shape: const StadiumBorder(),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            TextButton.icon(
              onPressed: isEmpty ? null : _moveSelected,
              icon: const Icon(Icons.drive_file_move_outlined),
              label: const Text('Move'),
            ),
            TextButton.icon(
              onPressed: isEmpty ? null : _deleteSelected,
              icon: const Icon(Icons.delete_outlined),
              label: const Text('Delete'),
            ),
          ],
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.leading, required this.title, required this.actions});

  final Widget? leading;
  final String title;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Padding(
    padding: EdgeInsets.fromLTRB(leading == null ? 16 : 4, 12, 8, 8),
    child: Row(
      children: [
        ?leading,
        if (leading != null) const SizedBox(width: 4),
        Expanded(
          child: Text(
            title,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.headlineSmall!.copyWith(fontWeight: FontWeight.w700),
          ),
        ),
        ...actions,
      ],
    ),
  );
}

class _QuickButton extends StatelessWidget {
  const _QuickButton({required this.icon, required this.label, required this.onPressed});

  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return FilledButton.icon(
      style: FilledButton.styleFrom(
        backgroundColor: colors.surfaceContainerHighest,
        foregroundColor: colors.onSurface,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(12))),
      ),
      onPressed: onPressed,
      icon: Icon(icon, size: 20),
      label: Text(label),
    );
  }
}

class _EntryTile extends StatelessWidget {
  const _EntryTile({
    super.key,
    required this.entry,
    required this.file,
    required this.folder,
    required this.canLink,
    required this.canShare,
    required this.isGrid,
    required this.isSelected,
    required this.onTap,
    required this.onLongPress,
    required this.onAction,
  });

  final FolderEntry entry;
  final String file;

  /// Where it is, for the results of a search.
  final String? folder;
  final bool canLink;
  final bool canShare;
  final bool isGrid;

  /// Null if nothing can be selected at the moment.
  final bool? isSelected;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final void Function(_Action) onAction;

  bool get _isHere => entry.state != EntryState.remoteOnly;

  List<(_Action, IconData, String)> get _actions => [
    if (_isHere && (isDesktop || !entry.isFolder))
      (_Action.open, Icons.open_in_new, isText(entry.path) ? 'Open in another app' : 'Open'),
    if (_isHere && canShare) (_Action.share, Icons.folder_shared_outlined, entry.shared ? 'Shared with …' : 'Share'),
    if (canLink) (_Action.link, Icons.link, 'Create a download link'),
    if (!entry.isFolder) (_Action.versions, Icons.history, 'Versions'),
    if (_isHere) ...const [
      (_Action.rename, Icons.edit_outlined, 'Rename'),
      (_Action.move, Icons.drive_file_move_outlined, 'Move'),
    ],
    if (_isHere && !entry.shared) (_Action.delete, Icons.delete_outlined, 'Delete'),
  ];

  Future<void> _showActions(BuildContext context) async {
    final action = await showModalBottomSheet<_Action>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: EntryIcon(entry: entry, file: file, size: 40),
                title: Text(p.posix.basename(entry.path), maxLines: 2, overflow: TextOverflow.ellipsis),
              ),
              const Divider(),
              for (final (action, icon, label) in _actions)
                ListTile(leading: Icon(icon), title: Text(label), onTap: () => Navigator.pop(context, action)),
            ],
          ),
        ),
      ),
    );
    if (action != null) onAction(action);
  }

  Widget _buildMenu(BuildContext context) {
    final isEnabled = _isHere || !entry.isFolder;
    if (MediaQuery.sizeOf(context).width < 640) {
      return IconButton(
        tooltip: 'Actions',
        icon: const Icon(Icons.more_vert),
        onPressed: isEnabled ? () => _showActions(context) : null,
      );
    }
    return PopupMenuButton<_Action>(
      tooltip: 'Actions',
      enabled: isEnabled,
      onSelected: onAction,
      itemBuilder: (_) => [
        for (final (action, icon, label) in _actions)
          PopupMenuItem(
            value: action,
            child: Row(
              spacing: 12,
              children: [
                Icon(icon, size: 20),
                Flexible(child: Text(label)),
              ],
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodySmall!.copyWith(color: theme.colorScheme.onSurfaceVariant);
    final details = [
      if (folder case final folder?) folder.isEmpty ? 'AnTaSync' : folder,
      if (entry.modified case final modified?) ...[
        formatSize(entry.size),
        if (!isGrid) 'changed ${formatAge(modified)}',
      ],
    ].join(', ');
    final (stateIcon, stateText) = switch (entry.state) {
      EntryState.synced => (null, ''),
      EntryState.pending => (Icons.sync, 'Waiting to be synced'),
      EntryState.remoteOnly => (Icons.cloud_download_outlined, 'Not on this device yet'),
    };
    final name = Text(
      p.posix.basename(entry.path),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      textAlign: isGrid ? TextAlign.center : null,
      style: theme.textTheme.bodyLarge,
    );
    final info = Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 4,
      children: [
        if (stateIcon != null)
          Tooltip(
            message: stateText,
            child: Icon(stateIcon, size: 16, color: theme.colorScheme.onSurfaceVariant),
          ),
        Flexible(
          child: Text(details, overflow: TextOverflow.ellipsis, style: muted),
        ),
      ],
    );
    final hasInfo = details.isNotEmpty || stateIcon != null;
    final end = switch (isSelected) {
      null => _buildMenu(context),
      final isSelected => Checkbox(value: isSelected, onChanged: _isHere ? (_) => onTap() : null),
    };
    final content = isGrid
        ? Stack(
            children: [
              Positioned.fill(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 20, 8, 4),
                  child: Column(
                    spacing: 4,
                    children: [
                      EntryIcon(entry: entry, file: file, size: 72),
                      Flexible(child: name),
                      if (hasInfo) info,
                    ],
                  ),
                ),
              ),
              Align(alignment: Alignment.topRight, child: end),
            ],
          )
        : Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
            child: Row(
              children: [
                EntryIcon(entry: entry, file: file, size: 48),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 2,
                    children: [name, if (hasInfo) info],
                  ),
                ),
                end,
              ],
            ),
          );
    return Material(
      color: isSelected ?? false ? theme.colorScheme.secondaryContainer : Colors.transparent,
      borderRadius: isGrid ? BorderRadius.circular(12) : null,
      clipBehavior: isGrid ? Clip.antiAlias : Clip.none,
      child: InkWell(onTap: onTap, onLongPress: onLongPress, child: content),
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
