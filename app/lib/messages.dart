import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';

/// What went wrong, for the user.
String describeError(Object error) => switch (error) {
  OfflineException() => 'Der Server ist nicht erreichbar.',
  AuthException() => 'Der Server hat den Zugriff abgelehnt.',
  ApiException(code: 'invalid-invite') =>
    'Die Einladung ist abgelaufen, schon benutzt oder gehört zu einem anderen Tresor.',
  ApiException(code: 'not-antasync') || ApiException(status: 404) => 'Unter dieser Adresse läuft kein AnTaSync-Server.',
  ApiException(code: 'protocol-mismatch') => 'App und Server passen nicht zusammen. Bitte beide aktualisieren.',
  ApiException(code: 'storage-full') => 'Der Speicher des Servers ist voll.',
  ApiException(:final status, :final code) => 'Der Server meldet einen Fehler ($status $code).',
  DecryptionException() => 'Die Daten auf dem Server sind beschädigt oder wurden verändert.',
  FolderMissingException() => 'Der Ordner ist nicht da.',
  FileSystemException(:final path) => 'Kein Zugriff auf ${path ?? 'die Datei'}.',
  _ => '$error',
};

String describeIssue(SyncIssue issue) => switch (issue.kind) {
  IssueKind.unreadable => 'Ordner nicht lesbar',
  IssueKind.badName => 'Name wird nicht unterstützt',
  IssueKind.caseCollision => 'Eine Datei unterscheidet sich nur in Groß- und Kleinschreibung',
  IssueKind.fileError => issue.detail,
  IssueKind.damaged => 'Auf dem Server beschädigt oder verändert',
};

String formatTime(DateTime time) {
  final local = time.toLocal();
  String two(int n) => '$n'.padLeft(2, '0');
  final clock = '${two(local.hour)}:${two(local.minute)}';
  final now = DateTime.now();
  final today = local.year == now.year && local.month == now.month && local.day == now.day;
  return today ? 'heute, $clock' : '${two(local.day)}.${two(local.month)}.${local.year}, $clock';
}

String formatSize(int bytes) {
  var value = bytes.toDouble();
  for (final unit in ['Byte', 'KB', 'MB', 'GB']) {
    if (value < 1000) {
      return '${value.toStringAsFixed(unit == 'Byte' || value >= 100 ? 0 : 1).replaceAll('.', ',')} $unit';
    }
    value /= 1000;
  }
  return '${value.toStringAsFixed(1).replaceAll('.', ',')} TB';
}

void showMessage(BuildContext context, String text) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

Future<bool> confirm(
  BuildContext context, {
  required String title,
  required String text,
  required String action,
}) async =>
    await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(text),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Abbrechen')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(action)),
        ],
      ),
    ) ??
    false;

/// Keeps text and forms readable on wide windows.
class PageBody extends StatelessWidget {
  const PageBody({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 600),
        child: ListView(padding: const EdgeInsets.all(16), children: children),
      ),
    ),
  );
}

/// Loads something from the server and shows the wait, the error or the result.
class Loader<T> extends StatefulWidget {
  const Loader({super.key, required this.load, required this.builder});

  final Future<T> Function() load;
  final Widget Function(BuildContext context, T value, VoidCallback reload) builder;

  @override
  State<Loader<T>> createState() => _LoaderState<T>();
}

class _LoaderState<T> extends State<Loader<T>> {
  late Future<T> _future = widget.load();

  void _reload() => setState(() {
    _future = widget.load();
  });

  @override
  Widget build(BuildContext context) => FutureBuilder<T>(
    future: _future,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
      if (snapshot.hasError) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 16,
            children: [
              Text(describeError(snapshot.error!), textAlign: TextAlign.center),
              FilledButton.tonal(onPressed: _reload, child: const Text('Noch einmal versuchen')),
            ],
          ),
        );
      }
      return widget.builder(context, snapshot.data as T, _reload);
    },
  );
}
