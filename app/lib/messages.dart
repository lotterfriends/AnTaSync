import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'desktop.dart';

/// What went wrong, for the user.
String describeError(Object error) => switch (error) {
  OfflineException() => 'The server cannot be reached.',
  AuthException() => 'The server refused access.',
  NotApprovedException(:final shortVaultId) =>
    'The operator of the server has to approve you first. Name them your vault: $shortVaultId.',
  NotSyncedException(:final path) => 'Not in sync yet: $path. Please try again when it is.',
  NotOnServerException() => 'The server does not have this file.',
  ApiException(code: 'invalid-invite') => 'The invite has expired, was already used or belongs to another vault.',
  ApiException(code: 'not-antasync') || ApiException(status: 404) => 'There is no AnTaSync server at this address.',
  ApiException(code: 'protocol-mismatch') => 'The app and the server do not match. Please update both.',
  ApiException(code: 'quota-exceeded') => 'There is no room left on the server.',
  ApiException(code: 'too-large') => 'These are too many files at once.',
  ApiException(code: 'user-limit') => 'The server takes no more users. Please ask its operator.',
  ApiException(code: 'storage-full') => 'The server is out of storage.',
  ApiException(:final status, :final code) => 'The server reports an error ($status $code).',
  DecryptionException() => 'The data on the server is damaged or was tampered with.',
  FileOperationException(:final reason) => switch (reason) {
    FileOperationError.invalidName => 'This name cannot be used.',
    FileOperationError.exists => 'There is already something with this name.',
    FileOperationError.intoItself => 'One of these folders is inside the other.',
    FileOperationError.containsSettings =>
      'This folder contains the settings of AnTaSync with the key, or lies in them. Please choose another one.',
  },
  PlatformException(code: 'unreadable') => 'A file could not be read.',
  NoAppException() => 'No app on this phone can open this file.',
  FolderMissingException() => 'The folder is not there.',
  FileSystemException(:final path) => 'No access to ${path ?? 'the file'}.',
  _ => '$error',
};

IconData statusIcon(SyncStatus status) => switch (status.phase) {
  SyncPhase.starting || SyncPhase.syncing => Icons.sync,
  SyncPhase.idle => status.issues.isEmpty ? Icons.check_circle : Icons.warning_amber,
  SyncPhase.offline => Icons.cloud_off,
  SyncPhase.busy => Icons.hourglass_empty,
  SyncPhase.needsAttention => Icons.error_outline,
};

String statusTitle(SyncStatus status) => switch (status.phase) {
  SyncPhase.starting || SyncPhase.syncing => 'Syncing …',
  SyncPhase.idle when status.issues.isEmpty => 'Everything is up to date',
  SyncPhase.idle => 'Up to date except for ${status.issues.length} files',
  SyncPhase.offline => 'Server unreachable',
  SyncPhase.busy => 'Another sync is running',
  SyncPhase.needsAttention => switch (status.problem) {
    SyncProblem.signedOut => 'No longer connected',
    SyncProblem.notApproved => 'Waiting for approval',
    SyncProblem.folderMissing => 'Folder is missing',
    SyncProblem.massDeletion => 'Many files are missing',
    SyncProblem.serverRollback => 'Server is behind',
    SyncProblem.serverError => 'Server error',
    _ => 'Unexpected error',
  },
};

String describeIssue(SyncIssue issue) => switch (issue.kind) {
  IssueKind.unreadable => 'Cannot be read',
  IssueKind.badName => 'Name is not supported',
  IssueKind.caseCollision => 'Another file or folder differs only in upper and lower case',
  IssueKind.link => 'A symbolic link took its place, what is behind it is not synced',
  IssueKind.fileError => issue.detail,
  IssueKind.damaged => 'Damaged or altered on the server, or from a newer version of the app',
  IssueKind.changing => 'Changes faster than it can be downloaded',
  IssueKind.quota => 'No room left for it on the server',
};

String formatTime(DateTime time) {
  final local = time.toLocal();
  String two(int n) => '$n'.padLeft(2, '0');
  final clock = '${two(local.hour)}:${two(local.minute)}';
  final now = DateTime.now();
  final today = local.year == now.year && local.month == now.month && local.day == now.day;
  return today ? 'today, $clock' : '${local.year}-${two(local.month)}-${two(local.day)}, $clock';
}

/// How long ago something was, as roughly as people say it.
String formatAge(DateTime time) {
  final age = DateTime.now().difference(time);
  for (final (days, unit) in [(365, 'year'), (30, 'month'), (7, 'week'), (1, 'day')]) {
    final count = age.inDays ~/ days;
    if (count > 0) return '$count $unit${count == 1 ? '' : 's'} ago';
  }
  for (final (count, unit) in [(age.inHours, 'hour'), (age.inMinutes, 'minute')]) {
    if (count > 0) return '$count $unit${count == 1 ? '' : 's'} ago';
  }
  return 'just now';
}

String formatSize(int bytes) {
  var value = bytes.toDouble();
  for (final unit in ['bytes', 'KB', 'MB', 'GB']) {
    if (value < 1000) {
      return '${value.toStringAsFixed(unit == 'bytes' || value >= 100 ? 0 : 1)} $unit';
    }
    value /= 1000;
  }
  return '${value.toStringAsFixed(1)} TB';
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
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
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
              FilledButton.tonal(onPressed: _reload, child: const Text('Try again')),
            ],
          ),
        );
      }
      return widget.builder(context, snapshot.data as T, _reload);
    },
  );
}
