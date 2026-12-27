import 'dart:async';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

import 'controller.dart';
import 'messages.dart';

/// Asks how the others should see this user, and what else [text] says. Null if cancelled.
Future<String?> _askForMyName(
  BuildContext context,
  AppController controller, {
  required String title,
  required String text,
  required String action,
}) async {
  final name = await showDialog<String>(
    context: context,
    builder: (_) => _TextDialog(
      title: title,
      text: text,
      label: 'Your name, for the others',
      action: action,
      initial: controller.myName,
      isValid: (name) => name.isNotEmpty && name.length <= 100,
    ),
  );
  if (name != null) controller.myName = name;
  return name;
}

/// Shares a folder that is not shared yet, and then shows who is in it.
Future<void> shareFolder(BuildContext context, AppController controller, String path) async {
  final name = p.posix.basename(path);
  final me = await _askForMyName(
    context,
    controller,
    title: 'Share $name?',
    text:
        'Everyone you invite can read, change and delete the files in this folder. It takes up your storage, not theirs. '
        'The server still cannot read it.\n\nOlder versions of the files from before are deleted.',
    action: 'Share',
  );
  if (me == null || !context.mounted) return;
  try {
    final id = await controller.vault!.sharing.share(path, me: me);
    controller.syncNow();
    if (!context.mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SharedFolderPage(controller: controller, id: id),
      ),
    );
  } on Exception catch (e) {
    if (context.mounted) showMessage(context, describeError(e));
  }
}

/// Opens the page of the shared folder at [path].
Future<void> openSharedFolder(BuildContext context, AppController controller, String path) async {
  try {
    final folder = (await controller.vault!.sharing.list()).where((folder) => folder.path == path).firstOrNull;
    if (!context.mounted) return;
    if (folder == null) {
      controller.syncNow();
      showMessage(context, 'This folder is not shared any more.');
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SharedFolderPage(controller: controller, id: folder.id),
      ),
    );
  } on Exception catch (e) {
    if (context.mounted) showMessage(context, describeError(e));
  }
}

/// All shared folders of this vault, and the way into others.
class SharedFoldersPage extends StatelessWidget {
  const SharedFoldersPage({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Shared folders')),
    body: Loader(
      load: () => controller.vault!.sharing.list(),
      builder: (context, folders, reload) {
        Future<void> open(Widget page) async {
          await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));
          if (context.mounted) reload();
        }

        return PageBody(
          children: [
            const Text(
              'Several people can work in a shared folder. To share one of yours, choose “Share” in the actions of the folder '
              'under “Files”.',
            ),
            const SizedBox(height: 8),
            for (final folder in folders)
              ListTile(
                leading: Icon(folder.path == null ? Icons.hourglass_empty : Icons.folder_shared_outlined),
                title: Text(folder.path ?? 'Waiting to be let in'),
                subtitle: Text(switch (folder) {
                  (:final code?, id: _, path: _, owner: _, waiting: _) => 'Your number: $code',
                  (:final waiting, id: _, path: _, owner: _, code: _) when waiting > 0 =>
                    waiting == 1 ? 'Someone wants to get in' : '$waiting people want to get in',
                  (owner: true, id: _, path: _, waiting: _, code: _) => 'Shared by you',
                  _ => 'Shared with you',
                }),
                onTap: () => open(SharedFolderPage(controller: controller, id: folder.id)),
              ),
            const SizedBox(height: 16),
            FilledButton.tonalIcon(
              onPressed: () => open(AcceptPage(controller: controller)),
              icon: const Icon(Icons.add_link),
              label: const Text('Open an invitation'),
            ),
          ],
        );
      },
    ),
  );
}

/// Looks at an invitation to a shared folder and accepts it.
class AcceptPage extends StatefulWidget {
  const AcceptPage({super.key, required this.controller, this.link});

  final AppController controller;
  final FolderLink? link;

  @override
  State<AcceptPage> createState() => _AcceptPageState();
}

class _AcceptPageState extends State<AcceptPage> {
  late final _link = TextEditingController(text: widget.link?.toString());
  late final _name = TextEditingController(text: widget.controller.myName);
  FolderOffer? _offer;
  String? _code;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    if (widget.link != null) unawaited(_look());
  }

  @override
  void dispose() {
    _link.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function(FolderSharing sharing) action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action(widget.controller.vault!.sharing);
    } on FormatException catch (e) {
      _error = e.message;
    } on Exception catch (e) {
      _error = describeError(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _look() => _run((sharing) async {
    final link = FolderLink.tryParse(_link.text);
    if (link == null) throw const FormatException('This is not a complete link to a shared folder.');
    _offer = await sharing.open(link);
  });

  Future<void> _accept() => _run((sharing) async {
    final name = _name.text.trim();
    if (name.isEmpty) throw const FormatException('Please enter your name.');
    widget.controller.myName = name;
    final code = await sharing.accept(_offer!, me: name);
    widget.controller.syncNow();
    if (code != null) {
      _code = code;
    } else if (mounted) {
      final messenger = ScaffoldMessenger.of(context);
      Navigator.pop(context);
      messenger.showSnackBar(SnackBar(content: Text('“${_offer!.name}” will be among your files in a moment.')));
    }
  });

  @override
  Widget build(BuildContext context) {
    final offer = _offer;
    final code = _code;
    final button = FilledButton(
      onPressed: _busy ? null : (offer == null ? _look : _accept),
      child: _busy
          ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
          : Text(offer == null ? 'Continue' : 'Accept'),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Invitation to a shared folder')),
      body: PageBody(
        children: [
          if (code != null) ...[
            const Text(
              'The owner of the folder has to let you in now. Tell them this number, for example on the phone. So they '
              'can be sure that it is you.',
            ),
            const SizedBox(height: 16),
            _Code(code),
            const SizedBox(height: 16),
            const Text('You find it again under “Shared folders”. The files arrive by themselves after that.'),
            const SizedBox(height: 16),
            FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
          ] else ...[
            if (offer == null)
              TextField(
                controller: _link,
                enabled: !_busy,
                autocorrect: false,
                decoration: const InputDecoration(labelText: 'Link', border: OutlineInputBorder()),
              )
            else ...[
              Text(
                offer.name == null ? 'Someone wants to share a folder with you.' : 'Folder “${offer.name}”',
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 8),
              const Text(
                'It becomes a folder among your files, on all your devices. What you change in it changes for the others '
                'too. They cannot see any of your other files.',
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _name,
                enabled: !_busy,
                decoration: const InputDecoration(labelText: 'Your name, for the others', border: OutlineInputBorder()),
              ),
            ],
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(error, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ),
            const SizedBox(height: 16),
            button,
          ],
        ],
      ),
    );
  }
}

/// Nobody knows the name of someone before their app has got the key of the folder.
String _nameOf(SharedFolderMember member) => member.name.isEmpty ? member.email : member.name;

/// Who is in a shared folder. Its owner can invite others here.
class SharedFolderPage extends StatelessWidget {
  const SharedFolderPage({super.key, required this.controller, required this.id});

  final AppController controller;
  final String id;

  FolderSharing get _sharing => controller.vault!.sharing;

  /// Without the members, there is an [error] in their place. It must not keep anyone from leaving.
  Future<({SharedFolder folder, List<SharedFolderMember> members, List<SharedFolderInvite> invites, String? error})>
  _load() async {
    final folder = (await _sharing.list()).where((folder) => folder.id == id).firstOrNull;
    if (folder == null) throw ApiException(403, 'no-access');
    var members = const <SharedFolderMember>[];
    var invites = const <SharedFolderInvite>[];
    String? error;
    if (folder.code == null) {
      try {
        (:members, :invites) = await _sharing.members(id);
      } on Exception catch (e) {
        error = describeError(e);
      }
    }
    return (folder: folder, members: members, invites: invites, error: error);
  }

  @override
  Widget build(BuildContext context) => Loader(
    load: _load,
    builder: (context, loaded, reload) {
      final (:folder, :members, :invites, :error) = loaded;
      final name = p.posix.basename(folder.path ?? '');
      final colors = Theme.of(context).colorScheme;

      Future<void> run(Future<void> Function() action) async {
        try {
          await action();
        } on Exception catch (e) {
          if (context.mounted) showMessage(context, describeError(e));
        }
        if (context.mounted) reload();
      }

      Future<void> createLink() async {
        final days = await showDialog<int>(context: context, builder: (_) => const _DaysDialog());
        if (days == null) return;
        await run(() async {
          final link = await _sharing.createLink(id, days: days);
          if (!context.mounted) return;
          await showDialog<void>(context: context, builder: (_) => _LinkDialog('$link'));
        });
      }

      Future<void> inviteByEmail() async {
        final email = await showDialog<String>(
          context: context,
          builder: (_) => _TextDialog(
            title: 'Invite by email',
            text:
                'The server sends an invitation. Once it is accepted, you let the other person in here, after you have '
                'compared a number.',
            label: 'Email address',
            action: 'Send',
            isValid: RegExp(r'^[^\s@]+@[^\s@]+$').hasMatch,
          ),
        );
        if (email == null) return;
        await run(() async {
          await _sharing.inviteByEmail(id, email);
          if (context.mounted) showMessage(context, 'Invitation sent to $email.');
        });
      }

      Future<void> admit(SharedFolderMember member) async {
        final yes = await showDialog<bool>(
          context: context,
          builder: (_) => AlertDialog(
            title: Text('Let ${member.email} in?'),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 16,
              children: [
                const Text(
                  'Ask them for the number that their app shows, for example on the phone, but not by email. It has to be '
                  'this one:',
                ),
                _Code(member.code!),
                const Text('If it is different, someone else is trying to get into the folder.'),
              ],
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('It is the same')),
            ],
          ),
        );
        if (yes ?? false) {
          await run(() => _sharing.admit(id, member));
          controller.syncNow();
        }
      }

      Future<void> remove(SharedFolderMember member) async {
        final who = _nameOf(member);
        final yes = await confirm(
          context,
          title: 'Remove $who?',
          text: member.active
              ? 'They keep the files they already have, but get nothing new and cannot change yours any more. All open links to '
                    'this folder stop working.'
              : 'They do not get into the folder.',
          action: 'Remove',
        );
        if (!yes) return;
        await run(() => _sharing.removeMember(id, member.id));
        controller.syncNow();
      }

      Future<void> leave() async {
        final waiting = folder.code != null;
        final yes = await confirm(
          context,
          title: waiting
              ? 'Withdraw?'
              : folder.owner
              ? 'Stop sharing $name?'
              : 'Leave $name?',
          text: waiting
              ? 'You then need a new invitation to get into the folder.'
              : folder.owner
              ? 'Everyone keeps the files as they are now, but changes no longer reach the others. The files become normal '
                    'files of yours. Their older versions are deleted.'
              : 'The files stay with you as normal files, and take up your storage from then on. Changes no longer reach the others.',
          action: waiting
              ? 'Withdraw'
              : folder.owner
              ? 'Stop sharing'
              : 'Leave',
        );
        if (!yes || !context.mounted) return;
        // The last sync can take a while. Meanwhile, the user may go somewhere else.
        final messenger = ScaffoldMessenger.of(context);
        final page = ModalRoute.of(context);
        void close() {
          if (page != null && page.isActive) page.navigator!.removeRoute(page);
        }

        try {
          await controller.leaveFolder(id);
          close();
        } on SharingException catch (e) {
          if (e.problem != SharingProblem.incomplete || !context.mounted) {
            messenger.showSnackBar(SnackBar(content: Text('$name: ${describeError(e)}')));
            return;
          }
          final anyway = await confirm(
            context,
            title: 'Some files are missing here',
            text:
                'Not all files of the folder are on this device, for example because there was no room for them. '
                '${folder.owner ? 'If you stop sharing now, the server deletes them.' : 'If you leave now, you do not get them any more.'}',
            action: folder.owner ? 'Stop sharing anyway' : 'Leave anyway',
          );
          if (!anyway) return;
          try {
            await controller.leaveFolder(id, force: true);
            close();
          } on Exception catch (e) {
            messenger.showSnackBar(SnackBar(content: Text(describeError(e))));
          }
        } on Exception catch (e) {
          messenger.showSnackBar(SnackBar(content: Text(describeError(e))));
        }
      }

      final gone = folder.path != null && !Directory(controller.vault!.files.absolute(folder.path!)).existsSync();
      final active = members.where((member) => member.active);
      final waiting = members.where((member) => !member.active);
      return Scaffold(
        appBar: AppBar(title: Text(folder.code == null ? name : 'Waiting to be let in')),
        body: PageBody(
          children: [
            if (folder.code case final code?) ...[
              const Text('The owner of the folder has to let you in. Tell them this number, for example on the phone.'),
              const SizedBox(height: 16),
              _Code(code),
            ],
            if (gone && controller.status.issues.any((issue) => issue.kind == IssueKind.sharedFolderGone))
              Card(
                child: ListTile(
                  leading: const Icon(Icons.warning_amber),
                  title: const Text('The folder is not on this device any more'),
                  subtitle: const Text('The others still have it.'),
                  trailing: TextButton(
                    onPressed: () => run(() => controller.restoreFolder(id)),
                    child: const Text('Download again'),
                  ),
                ),
              ),
            for (final member in waiting)
              Card(
                color: colors.secondaryContainer,
                child: ListTile(
                  leading: const Icon(Icons.person_add_alt),
                  title: Text('${member.email} wants to get in'),
                  trailing: Wrap(
                    children: [
                      TextButton(onPressed: () => remove(member), child: const Text('Decline')),
                      if (member.code != null) TextButton(onPressed: () => admit(member), child: const Text('Let in')),
                    ],
                  ),
                ),
              ),
            for (final member in active)
              ListTile(
                leading: const Icon(Icons.person_outline),
                title: Text(member.isThis ? '${member.name} (you)' : _nameOf(member)),
                subtitle: member.owner || member.email.isNotEmpty
                    ? Text([if (member.owner) 'Owner', if (member.email.isNotEmpty) member.email].join(', '))
                    : null,
                trailing: folder.owner && !member.isThis
                    ? IconButton(
                        tooltip: 'Remove',
                        icon: const Icon(Icons.person_remove_outlined),
                        onPressed: () => remove(member),
                      )
                    : null,
              ),
            if (error != null) Text(error),
            if (folder.owner && error == null) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.icon(
                    onPressed: createLink,
                    icon: const Icon(Icons.link),
                    label: const Text('Create a link'),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: inviteByEmail,
                    icon: const Icon(Icons.mail_outline),
                    label: const Text('Invite by email'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              for (final invite in invites)
                ListTile(
                  leading: Icon(invite.email.isEmpty ? Icons.link : Icons.mail_outline),
                  title: Text(invite.email.isEmpty ? 'Link' : invite.email),
                  subtitle: Text('Valid until ${formatTime(invite.expiresAt)}'),
                  trailing: TextButton(
                    onPressed: () => run(() => _sharing.removeInvite(id, invite.id)),
                    child: const Text('Withdraw'),
                  ),
                ),
            ],
            const Divider(),
            ListenableBuilder(
              listenable: controller,
              builder: (context, _) => ListTile(
                enabled: !controller.leaving.contains(id),
                subtitle: controller.leaving.contains(id) ? const Text('Syncing the last changes …') : null,
                leading: const Icon(Icons.logout),
                title: Text(
                  folder.code != null
                      ? 'Withdraw'
                      : folder.owner
                      ? 'Stop sharing'
                      : 'Leave this folder',
                ),
                onTap: leave,
              ),
            ),
          ],
        ),
      );
    },
    // The bar with the way back is there while the page loads, too.
    frame: (child) => Scaffold(
      appBar: AppBar(title: const Text('Shared folder')),
      body: child,
    ),
  );
}

/// A number for two people to compare.
class _Code extends StatelessWidget {
  const _Code(this.code);

  final String code;

  @override
  Widget build(BuildContext context) => Center(
    child: SelectableText(
      code,
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.titleLarge?.copyWith(fontFamily: 'monospace'),
    ),
  );
}

class _DaysDialog extends StatelessWidget {
  const _DaysDialog();

  @override
  Widget build(BuildContext context) => SimpleDialog(
    title: const Text('How long should the link work?'),
    children: [
      for (final (days, text) in const [(1, 'One day'), (7, 'One week'), (30, '30 days'), (365, 'One year')])
        SimpleDialogOption(
          onPressed: () => Navigator.pop(context, days),
          child: Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(text)),
        ),
    ],
  );
}

class _LinkDialog extends StatelessWidget {
  const _LinkDialog(this.link);

  final String link;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Link to the folder'),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 16,
      children: [
        SelectableText(link),
        const Text(
          'Everyone who has this link can read and change the folder, so send it only to people you trust. They need an '
          'account on this server. The link cannot be shown again.',
        ),
      ],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
      FilledButton.icon(
        onPressed: () async {
          final messenger = ScaffoldMessenger.of(context);
          await Clipboard.setData(ClipboardData(text: link));
          messenger.showSnackBar(const SnackBar(content: Text('Link copied.')));
          if (context.mounted) Navigator.pop(context);
        },
        icon: const Icon(Icons.copy),
        label: const Text('Copy'),
      ),
    ],
  );
}

class _TextDialog extends StatefulWidget {
  const _TextDialog({
    required this.title,
    required this.text,
    required this.label,
    required this.action,
    required this.isValid,
    this.initial = '',
  });

  final String title, text, label, action, initial;
  final bool Function(String) isValid;

  @override
  State<_TextDialog> createState() => _TextDialogState();
}

class _TextDialogState extends State<_TextDialog> {
  late final _text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _text.text.trim();
    if (widget.isValid(text)) Navigator.pop(context, text);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.title),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 16,
      children: [
        Text(widget.text),
        TextField(
          controller: _text,
          autofocus: true,
          decoration: InputDecoration(labelText: widget.label),
          onSubmitted: (_) => _submit(),
        ),
      ],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
      ListenableBuilder(
        listenable: _text,
        builder: (context, _) =>
            FilledButton(onPressed: widget.isValid(_text.text.trim()) ? _submit : null, child: Text(widget.action)),
      ),
    ],
  );
}
