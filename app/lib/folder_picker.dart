import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'desktop.dart';

String get folderPickerRoot => Platform.isAndroid ? '/storage/emulated/0' : '/';

String get defaultFolder => p.join(
  Platform.isAndroid ? folderPickerRoot : Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? '/',
  'AnTaSync',
);

/// Lets the user choose a folder, below [root] if given. On a PC this is the dialog of the desktop,
/// which knows no such limit, and Android's own dialog does not give out plain paths.
Future<String?> pickFolder(BuildContext context, String initial, {String? root}) {
  if (isDesktop && root == null) {
    return getDirectoryPath(initialDirectory: _existing(initial, folderPickerRoot), confirmButtonText: 'Use folder');
  }
  return Navigator.push(
    context,
    MaterialPageRoute<String>(builder: (_) => _FolderPicker(initial, root ?? folderPickerRoot), fullscreenDialog: true),
  );
}

/// The closest folder at or above [path] that exists.
String _existing(String path, String root) {
  var dir = path;
  while (dir != root && !Directory(dir).existsSync()) {
    final parent = p.dirname(dir);
    if (parent == dir) return root;
    dir = parent;
  }
  return dir;
}

class _FolderPicker extends StatefulWidget {
  const _FolderPicker(this.initial, this.root);

  final String initial;
  final String root;

  @override
  State<_FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<_FolderPicker> {
  late String _current = _existing(widget.initial, widget.root);

  List<String>? _children() {
    try {
      return [
        for (final entry in Directory(_current).listSync())
          if (entry is Directory && !p.basename(entry.path).startsWith('.')) p.basename(entry.path),
      ]..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _create() async {
    final name = await askForName(context, title: 'New folder', action: 'Create');
    if (name == null || !mounted) return;
    final path = p.join(_current, name);
    try {
      Directory(path).createSync();
      setState(() => _current = path);
    } on FileSystemException catch (e) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Could not create the folder:  ${e.osError?.message ?? e.message}')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final children = _children();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Choose a folder'),
        actions: [
          IconButton(onPressed: _create, tooltip: 'New folder', icon: const Icon(Icons.create_new_folder_outlined)),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            ListTile(
              leading: const Icon(Icons.folder_open),
              title: Text(_current),
              trailing: IconButton(
                tooltip: 'Up one level',
                icon: const Icon(Icons.arrow_upward),
                onPressed: _current == widget.root ? null : () => setState(() => _current = p.dirname(_current)),
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: children == null
                  ? const Center(child: Text('This folder cannot be read.'))
                  : children.isEmpty
                  ? const Center(child: Text('No subfolders'))
                  : ListView(
                      children: [
                        for (final name in children)
                          ListTile(
                            leading: const Icon(Icons.folder_outlined),
                            title: Text(name),
                            onTap: () => setState(() => _current = p.join(_current, name)),
                          ),
                      ],
                    ),
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: () => Navigator.pop(context, _current),
                  child: const Text('Use this folder'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Asks for the name of a file or folder.
Future<String?> askForName(
  BuildContext context, {
  required String title,
  required String action,
  String initial = '',
}) => showDialog<String>(
  context: context,
  builder: (_) => _NameDialog(title: title, action: action, initial: initial),
);

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.action, required this.initial});

  final String title;
  final String action;
  final String initial;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _name = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (name.isNotEmpty && !name.contains('/') && name != '..' && name != '.') Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    content: TextField(
      controller: _name,
      autofocus: true,
      decoration: const InputDecoration(labelText: 'Name'),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      FilledButton(onPressed: _submit, child: Text(widget.action)),
    ],
  );
}
