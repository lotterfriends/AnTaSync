import 'dart:async';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'desktop.dart';

/// What went wrong, for the user.
String describeError(Object error) => switch (error) {
  OfflineException() => 'The server cannot be reached.',
  AuthException() => 'The server refused access.',
  NotApprovedException(:final shortVaultId) =>
    'The operator of the server has to approve you first. Name them your vault: $shortVaultId.',
  PairingException(:final problem) => switch (problem) {
    PairingProblem.unknownCode =>
      'The server does not know this code. Check the first digits and the address of the server, or make a new code on '
          'the other device. Each one works once, and for 10 minutes.',
    PairingProblem.wrongCode => 'The code was wrong. Please make a new one and try again.',
    PairingProblem.ended =>
      'The code was wrong, the other device refused, or the time is over. Please make a new code there.',
    PairingProblem.interrupted => 'The connection broke. Please make a new code on the other device and try again.',
    PairingProblem.unsupported =>
      'The server does not support short codes yet. Please scan the QR code, or paste the long code.',
  },
  NotSyncedException(:final path) => 'Not in sync yet: $path. Please try again when it is.',
  LinkToSharedException() => 'Links do not work with shared folders yet, or with folders that contain one.',
  NotOnServerException() => 'The server does not have this file.',
  ApiException(status: 404, code: 'invalid-invite') => 'The invitation has expired, was withdrawn or already used.',
  ApiException(code: 'already-member') => 'You are already in this folder.',
  ApiException(code: 'no-access') => 'You have no access to this folder (any more).',
  ApiException(code: 'not-owner') => 'Only the owner of the folder can do that.',
  ApiException(code: 'mail-off') => 'This server does not send emails. Please create a link instead.',
  ApiException(code: 'unknown-address') =>
    'The server does not know its own address, so it cannot send invitations. Please create a link instead, or ask its '
        'operator to set ANTASYNC_URL.',
  ApiException(code: 'mail-failed') => 'The server could not send the email.',
  ApiException(code: 'too-many-requests') => 'Too many invitations in a short time. Please try again later.',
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
    FileOperationError.shared => 'It is a shared folder, or contains one. Leave the shared folder first.',
    FileOperationError.intoShared => 'A shared folder cannot be in another one.',
  },
  PlatformException(code: 'unreadable') => 'A file could not be read.',
  SharingException(:final problem) => switch (problem) {
    SharingProblem.nested => 'A shared folder cannot be in another one.',
    SharingProblem.noFolder => 'This folder is not on this device.',
    SharingProblem.otherServer => 'This invitation is for another server than yours.',
    SharingProblem.incomplete => 'Not all files of the folder are on this device yet.',
    SharingProblem.unsupported =>
      'The server does not support shared folders yet. Please ask its operator to update it.',
  },
  SyncBusyException() => 'Another sync is running. Please try again in a moment.',
  MassDeletionException() => 'Many files are missing. Please look under “Sync” first.',
  NoAppException() => 'No app on this phone can open this file.',
  FolderMissingException() => 'The folder is not there.',
  FileSystemException(:final path) => 'No access to ${path ?? 'the file'}.',
  _ => '$error',
};

IconData statusIcon(SyncStatus status) => switch (status.phase) {
  SyncPhase.starting || SyncPhase.syncing => Icons.sync,
  SyncPhase.idle when status.requests.isNotEmpty => Icons.person_add_alt,
  SyncPhase.idle => status.issues.isEmpty ? Icons.check_circle : Icons.warning_amber,
  SyncPhase.offline => Icons.cloud_off,
  SyncPhase.busy => Icons.hourglass_empty,
  SyncPhase.needsAttention => Icons.error_outline,
};

String statusTitle(SyncStatus status) => switch (status.phase) {
  SyncPhase.starting || SyncPhase.syncing => 'Syncing …',
  SyncPhase.idle when status.requests.isNotEmpty => 'Someone wants to get into “${status.requests.first}”',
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
  IssueKind.sharedFolderGone =>
    'The shared folder is not on this device any more, but the others still have it. “Shared folders” brings it back, '
        'or lets you leave it',
  IssueKind.sharedFolderRefused => 'The server refuses the shared folder (${issue.detail})',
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
  const Loader({super.key, required this.load, required this.builder, this.frame, this.news});

  final Future<T> Function() load;
  final Widget Function(BuildContext context, T value, VoidCallback reload) builder;

  /// Goes around the wait and the error, if the page needs to.
  final Widget Function(Widget child)? frame;

  /// Tells that there is something new to load. What is shown stays until it is here.
  final Listenable? news;

  @override
  State<Loader<T>> createState() => _LoaderState<T>();
}

class _LoaderState<T> extends State<Loader<T>> {
  late Future<T> _future = widget.load();

  /// Counts what was loaded. [_shown] is the number of what is on the screen, which nothing older replaces.
  int _loads = 0;
  int _shown = 0;
  Timer? _retry;

  @override
  void initState() {
    super.initState();
    widget.news?.addListener(_onNews);
  }

  @override
  void dispose() {
    widget.news?.removeListener(_onNews);
    _retry?.cancel();
    super.dispose();
  }

  Future<void> _onNews() async {
    _retry?.cancel();
    final load = ++_loads;
    try {
      final value = await widget.load();
      // With a finished future, there is no wait to be shown.
      if (!mounted || load < _shown) return;
      setState(() {
        _shown = load;
        _future = SynchronousFuture(value);
      });
    } on Exception {
      // The user did not ask for it, so there is no error to show.
      if (mounted && load == _loads) _retry = Timer(const Duration(seconds: 10), _onNews);
    }
  }

  void _reload() => setState(() {
    _shown = ++_loads;
    _future = widget.load();
  });

  @override
  Widget build(BuildContext context) => FutureBuilder<T>(
    future: _future,
    builder: (context, snapshot) {
      Widget framed(Widget child) => widget.frame?.call(child) ?? child;
      if (snapshot.connectionState != ConnectionState.done) {
        return framed(const Center(child: CircularProgressIndicator()));
      }
      if (snapshot.hasError) {
        return framed(
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 16,
              children: [
                Text(describeError(snapshot.error!), textAlign: TextAlign.center),
                FilledButton.tonal(onPressed: _reload, child: const Text('Try again')),
              ],
            ),
          ),
        );
      }
      return widget.builder(context, snapshot.data as T, _reload);
    },
  );
}
