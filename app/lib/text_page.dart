import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'controller.dart';
import 'desktop.dart';
import 'messages.dart';

/// As in server/site/account/script.js.
const _markdown = {'.md', '.markdown'};
const _texts = {
  ..._markdown,
  ...{'.txt', '.text', '.csv', '.tsv', '.log', '.json', '.xml', '.yaml', '.yml', '.ini', '.conf', '.cfg', '.toml'},
  ...{'.properties', '.env'},
};

/// Larger ones are left to other apps.
const maxTextSize = 1000000;

/// Whether the app can show the file itself, going by its name.
bool isText(String path) {
  final name = p.posix.basename(path).toLowerCase();
  // Not `p.extension`: for that, `.env` has none.
  final dot = name.lastIndexOf('.');
  return dot >= 0 && _texts.contains(name.substring(dot));
}

/// The text of a file, with what is needed to write it back the same way.
class TextContent {
  TextContent._(this.text, {this.editable = true, this._bom = false, this._lineEnd = '\n'});

  factory TextContent.decode(Uint8List bytes) {
    final bom = bytes.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF;
    try {
      final text = utf8.decode(bytes);
      final lineEnds = {for (final match in RegExp(r'\r\n?|\n').allMatches(text)) match[0]!};
      return TextContent._(
        text.replaceAll(RegExp(r'\r\n?'), '\n'),
        editable: lineEnds.length < 2,
        bom: bom,
        lineEnd: lineEnds.firstOrNull ?? '\n',
      );
    } on FormatException {
      return TextContent._(utf8.decode(bytes, allowMalformed: true), editable: false);
    }
  }

  /// With `\n` between the lines.
  final String text;

  /// False for a text in another encoding than UTF-8, or with several kinds of line ends, because saving would damage it.
  final bool editable;
  final bool _bom;
  final String _lineEnd;

  Uint8List encode(String text) => utf8.encode('${_bom ? '\uFEFF' : ''}${text.replaceAll('\n', _lineEnd)}');
}

/// Shows a text file, Markdown with its formatting, and lets the user change it.
class TextPage extends StatefulWidget {
  const TextPage({super.key, required this.controller, required this.path});

  final AppController controller;
  final String path;

  @override
  State<TextPage> createState() => _TextPageState();
}

class _TextPageState extends State<TextPage> {
  late final Vault _vault = widget.controller.vault!;
  late String _path = widget.path;
  final _editor = TextEditingController();
  final _focus = FocusNode();
  TextContent? _content;
  FileInfo? _info;
  String? _error;
  bool _editing = false;

  bool get _unsaved => _editing && _editor.text != _content!.text;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onSync);
    _editor.addListener(_guardQuit);
    _load();
  }

  @override
  void dispose() {
    widget.controller
      ..removeListener(_onSync)
      ..confirmQuit = null;
    _editor.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// Quitting in the tray menu works without the window, where the text is easily forgotten.
  void _guardQuit() => widget.controller.confirmQuit = _unsaved ? _confirmDiscard : null;

  Future<bool> _confirmDiscard() => confirm(
    context,
    title: 'Discard your changes?',
    text: 'What you changed in this file is not saved yet.',
    action: 'Discard',
  );

  /// Another device may have changed the file. A text that is being edited stays as it is.
  void _onSync() {
    if (!_editing && _vault.files.stat(_path) != _info) setState(_load);
  }

  void _load() {
    try {
      // Taken first: a change right after it is noticed when saving.
      final info = _vault.files.stat(_path);
      if (info == null) {
        _error = 'This file is not here any more.';
      } else {
        final content = TextContent.decode(File(_vault.files.absolute(_path)).readAsBytesSync());
        _content = content;
        _editor.text = content.text;
        _error = null;
      }
      _info = info;
    } on FileSystemException catch (e) {
      _error = describeError(e);
    }
  }

  void _edit() {
    // Without a sync in between, a change by another program is only noticed here.
    if (_vault.files.stat(_path) != _info) _load();
    setState(() => _editing = _error == null && _content!.editable);
    if (!_editing) return;
    _editor.selection = const TextSelection.collapsed(offset: 0);
    _focus.requestFocus();
  }

  void _save() {
    final content = _content!;
    final text = _editor.text;
    try {
      final path = _vault.files.write(_path, content.encode(text), expected: _info!, device: _vault.config.deviceName);
      final isCopy = path != _path;
      setState(() {
        _path = path;
        _editing = false;
        _load();
        _guardQuit();
      });
      widget.controller.syncNow();
      showMessage(
        context,
        isCopy
            ? 'The file was changed elsewhere in the meantime. Your text is next to it, as “${p.posix.basename(path)}”.'
            : 'Saved',
      );
    } on Exception catch (e) {
      showMessage(context, describeError(e));
    }
  }

  Future<void> _stopEditing() async {
    if (_unsaved && !await _confirmDiscard() || !mounted) return;
    setState(() {
      _editing = false;
      _load();
      _guardQuit();
    });
  }

  Future<void> _open(String target) async {
    try {
      await openWithSystem(target);
    } on Exception catch (e) {
      if (mounted) showMessage(context, describeError(e));
    }
  }

  void _openLink(String? href) {
    // Everything else, like a path, could start a program.
    if (href != null && const {'http', 'https', 'mailto'}.contains(Uri.tryParse(href)?.scheme)) {
      unawaited(_open(href));
    } else {
      showMessage(context, 'Only links to web pages and email addresses can be opened here.');
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_editing,
    onPopInvokedWithResult: (didPop, _) {
      if (!didPop) unawaited(_stopEditing());
    },
    child: CallbackShortcuts(
      bindings: {
        if (_editing) ...{
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save,
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true): _save,
        },
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(p.posix.basename(_path)),
          actions: [
            if (_editing)
              FilledButton(onPressed: _save, child: const Text('Save'))
            else if (_error == null) ...[
              IconButton(
                tooltip: _content!.editable
                    ? 'Edit'
                    : 'The encoding or the line ends of this file do not allow editing here',
                icon: const Icon(Icons.edit_outlined),
                onPressed: _content!.editable ? _edit : null,
              ),
              IconButton(
                tooltip: 'Open in another app',
                icon: const Icon(Icons.open_in_new),
                onPressed: () => _open(_vault.files.absolute(_path)),
              ),
            ],
            const SizedBox(width: 8),
          ],
        ),
        body: SafeArea(child: _body(context)),
      ),
    ),
  );

  Widget _body(BuildContext context) {
    if (_error case final error?) return Center(child: Text(error));
    if (!_editing && _markdown.contains(p.posix.extension(_path).toLowerCase())) {
      return SelectionArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 800),
              child: SizedBox(
                width: double.infinity,
                child: MarkdownBody(
                  data: _content!.text,
                  blockSyntaxes: const [_HtmlAsText()],
                  styleSheet: _style(Theme.of(context)),
                  onTapLink: (_, href, _) => _openLink(href),
                  // Loading it would tell its server who reads the file.
                  imageBuilder: (_, _, alt) => Text('[${alt == null || alt.isEmpty ? 'Picture' : alt}]'),
                ),
              ),
            ),
          ),
        ),
      );
    }
    return TextField(
      controller: _editor,
      focusNode: _focus,
      readOnly: !_editing,
      expands: true,
      maxLines: null,
      textAlignVertical: TextAlignVertical.top,
      keyboardType: TextInputType.multiline,
      autocorrect: false,
      style: _monospace(Theme.of(context)),
      decoration: const InputDecoration(
        filled: false,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        contentPadding: EdgeInsets.all(16),
      ),
    );
  }
}

/// Shows HTML in a Markdown file as text. Without this, the package leaves it out, with everything in it.
class _HtmlAsText extends md.HtmlBlockSyntax {
  const _HtmlAsText();

  @override
  md.Node parse(md.BlockParser parser) {
    final html = super.parse(parser);
    return html.textContent.trimLeft().startsWith('<!--') ? html : md.Element('p', [html]);
  }
}

TextStyle _monospace(ThemeData theme) =>
    theme.textTheme.bodyMedium!.copyWith(fontFamily: 'monospace', fontFamilyFallback: const ['Consolas', 'Menlo']);

/// All of it, because the package would take what is missing from a theme that this app does not have.
MarkdownStyleSheet _style(ThemeData theme) {
  final colors = theme.colorScheme;
  final fonts = theme.textTheme;
  final text = fonts.bodyLarge!.copyWith(color: colors.onSurface);
  final soft = text.copyWith(color: colors.onSurfaceVariant);
  TextStyle heading(TextStyle? style) => style!.copyWith(color: colors.onSurface, fontWeight: FontWeight.w600);
  const above = EdgeInsets.only(top: 12);
  final box = BoxDecoration(color: colors.surfaceContainerHighest, borderRadius: BorderRadius.circular(6));
  return MarkdownStyleSheet(
    a: TextStyle(color: colors.primary, decoration: TextDecoration.underline, decorationColor: colors.primary),
    p: text,
    code: _monospace(theme).copyWith(color: colors.onSurface, backgroundColor: colors.surfaceContainerHighest),
    h1: heading(fonts.headlineMedium),
    h2: heading(fonts.headlineSmall),
    h2Padding: above,
    h3: heading(fonts.titleLarge),
    h3Padding: above,
    h4: heading(fonts.titleMedium),
    h4Padding: above,
    h5: heading(fonts.titleSmall),
    h5Padding: above,
    h6: heading(fonts.titleSmall),
    h6Padding: above,
    blockquote: soft,
    blockquoteDecoration: BoxDecoration(
      border: Border(left: BorderSide(color: colors.outlineVariant, width: 3)),
    ),
    img: soft,
    checkbox: text.copyWith(color: colors.primary),
    blockSpacing: 12,
    listBullet: text,
    tableHead: text.copyWith(fontWeight: FontWeight.w600),
    tableBody: text,
    tableHeadAlign: TextAlign.start,
    tableBorder: TableBorder.all(color: colors.outlineVariant),
    tableColumnWidth: const IntrinsicColumnWidth(),
    codeblockPadding: const EdgeInsets.all(12),
    codeblockDecoration: box,
    horizontalRuleDecoration: BoxDecoration(
      border: Border(top: BorderSide(color: colors.outlineVariant)),
    ),
  );
}
