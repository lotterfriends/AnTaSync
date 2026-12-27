import 'dart:io';

import 'package:path/path.dart' as p;

import 'api.dart';
import 'config.dart';
import 'crypto.dart';
import 'file_manager.dart';
import 'files.dart';
import 'folder_keys.dart';
import 'manifest.dart';
import 'shared_folders.dart';

/// A folder that is shared with others. [path] is where it is in the synced folder, or null as long as the owner has not let
/// this user in. Then [code] is what both can compare.
typedef SharedFolder = ({String id, String? path, bool owner, int waiting, String? code});

/// Someone in a shared folder, or waiting for the owner, who then sees the [code] and the [email] of the invitation. Without a
/// [code], what they sent makes no sense.
typedef SharedFolderMember = ({
  String id,
  String name,
  String email,
  bool owner,
  bool active,
  bool isThis,
  String? code,
  String publicKey,
});

/// An open invitation. Without an [email] it is a link.
typedef SharedFolderInvite = ({String id, String email, DateTime expiresAt});

/// An invitation that was looked at, but not accepted yet. The [name] of the folder is unknown if it came by email.
class FolderOffer {
  FolderOffer._(this._link, this._folderId, this._key);

  final FolderLink _link;
  final String _folderId;
  final FolderKey? _key;

  String? get name => _key?.safeName;
}

enum SharingProblem {
  /// The folder contains a shared one, or lies in one.
  nested,

  /// There is no such folder on this device, or it is the synced folder itself.
  noFolder,

  /// The invitation is for another server than the one of this device.
  otherServer,

  /// Some files of the folder are not on this device yet.
  incomplete,

  /// The server is too old for shared folders.
  unsupported,
}

class SharingException implements Exception {
  SharingException(this.problem);
  final SharingProblem problem;
  @override
  String toString() => 'SharingException: ${problem.name}';
}

/// Lets several users edit the same folder. Every shared folder has a key of its own, which only its members get. What
/// changes here takes effect on this device with the next sync.
class FolderSharing {
  FolderSharing(this._config, this._keys, this._store, this._api);

  final DeviceConfig _config;
  final VaultKeys _keys;
  final ConfigStore _store;
  final Api _api;

  Future<List<RemoteFolder>> _folders() async =>
      (await _api.folders())?.folders ?? (throw SharingException(SharingProblem.unsupported));

  Future<List<SharedFolder>> list() async {
    final result = <SharedFolder>[];
    for (final folder in await _folders()) {
      String? path, code;
      try {
        final place = await FolderPlace.open(_keys, folder.folderId, folder.sealed);
        if (place.key != null) {
          path = place.path;
        } else {
          // From the own key pair, not from what the server says about it.
          code = await FolderGrant.code(folder.folderId, place.publicKey);
        }
      } on DecryptionException {
        path = 'Unknown folder ${folder.folderId.substring(0, 8)}';
      }
      result.add((id: folder.folderId, path: path, owner: folder.owner, waiting: folder.waiting, code: code));
    }
    return result;
  }

  Future<RemoteMembership> _membership(String folderId, FolderPlace place) async {
    final memberId = encodeHex(randomBytes(16));
    final key = place.key;
    return (
      memberId: memberId,
      sealed: await _keys.sealFolder(folderId, place.toJson()),
      encName: key == null ? '' : await (await VaultKeys.derive(key)).sealMemberName(memberId, place.me),
    );
  }

  /// Shares the folder at the relative path [folder], with everything in it. [me] is how the others see this user. Returns its id.
  Future<String> share(String folder, {required String me}) async {
    final path = p.split(p.normalize(folder)).join('/');
    if (path == '.' || !isValidPath(path, windows: Platform.isWindows) || path.split('/').any(isIgnoredName)) {
      throw SharingException(SharingProblem.noFolder);
    }
    for (final other in await list()) {
      if (other.path case final shared? when '$shared/'.startsWith('$path/') || '$path/'.startsWith('$shared/')) {
        throw SharingException(SharingProblem.nested);
      }
    }
    final files = FileManager(_config.folder, _store.statePath);
    if (!files.isFolder(path)) throw SharingException(SharingProblem.noFolder);
    final keys = await VaultKeys.generate();
    final place = FolderPlace(me: me, key: keys.masterKey, path: path, converted: true);
    await _api.createFolder(keys.vaultId, await _membership(keys.vaultId, place));
    markFolder(LocalFolder(_config.folder), path, keys.vaultId);
    return keys.vaultId;
  }

  Future<({VaultKeys keys, FolderPlace place})> _open(String folderId) async {
    final folder = (await _folders()).where((folder) => folder.folderId == folderId).firstOrNull;
    if (folder == null) throw ApiException(403, 'no-access');
    final place = await FolderPlace.open(_keys, folderId, folder.sealed);
    final key = place.key;
    if (key == null) throw ApiException(403, 'no-access');
    final keys = await VaultKeys.derive(key);
    if (keys.vaultId != folderId) throw DecryptionException('folder');
    return (keys: keys, place: place);
  }

  FolderKey _key(FolderPlace place) => FolderKey(place.key!, place.path.split('/').last);

  /// Who is in the folder, and the open invitations, which only the owner gets to see.
  Future<({List<SharedFolderMember> members, List<SharedFolderInvite> invites})> members(String folderId) async {
    final keys = (await _open(folderId)).keys;
    final mine = (await _folders()).where((folder) => folder.folderId == folderId).firstOrNull?.memberId;
    final answer = await _api.folderMembers(folderId);
    final members = <SharedFolderMember>[];
    for (final m in answer.members) {
      String name;
      try {
        name = m.encName.isEmpty ? '' : await keys.openMemberName(m.memberId, m.encName);
      } on DecryptionException {
        name = 'Unknown user';
      } on FormatException {
        name = 'Unknown user';
      }
      String? code;
      try {
        if (!m.active) code = await FolderGrant.code(folderId, m.publicKey);
      } on FormatException {
        // Can still be removed, but not let in.
      }
      members.add((
        id: m.memberId,
        name: name,
        email: m.email,
        owner: m.owner,
        active: m.active,
        isThis: m.memberId == mine,
        code: code,
        publicKey: m.publicKey,
      ));
    }
    return (members: members, invites: answer.invites);
  }

  /// Everyone who has the link can get in, for so many [days]. It contains the key of the folder.
  Future<FolderLink> createLink(String folderId, {required int days}) async {
    final place = (await _open(folderId)).place;
    final link = FolderLink(server: _config.server, secret: encodeBase64Url(randomBytes(32)));
    await _api.createFolderLink(
      folderId,
      token: await link.token(),
      box: await link.sealKey(folderId, _key(place)),
      days: days,
    );
    return link;
  }

  /// The server sends a message. It does not get the key, so [admit] has to follow when the other side has accepted.
  Future<void> inviteByEmail(String folderId, String email) => _api.inviteToFolder(folderId, email.trim());

  /// Lets someone in who has accepted an email. The code of [member] should be the same as on the other side.
  Future<void> admit(String folderId, SharedFolderMember member) async => _api.admitMember(
    folderId,
    member.id,
    publicKey: member.publicKey,
    grant: await FolderGrant.sealKey(folderId, member.publicKey, _key((await _open(folderId)).place)),
  );

  /// Also ends all links to the folder, because they would let the member in again.
  Future<void> removeMember(String folderId, String memberId) => _api.removeMember(folderId, memberId);

  Future<void> removeInvite(String folderId, String id) => _api.removeFolderInvite(folderId, id);

  /// Leaves the folder, or ends the sharing for everyone if it belongs to this user. The files stay on all devices.
  Future<void> leave(String folderId) => _api.leaveFolder(folderId);

  /// Looks at an invitation without accepting it.
  Future<FolderOffer> open(FolderLink link) async {
    if (link.server != _config.server) throw SharingException(SharingProblem.otherServer);
    await _folders();
    final found = await _api.openFolderInvite(await link.token());
    if (link.byEmail) return FolderOffer._(link, found.folderId, null);
    return FolderOffer._(link, found.folderId, await link.openKey(found.folderId, found.box));
  }

  /// Returns the code to compare with the owner if they have to agree first, or else null.
  Future<String?> accept(FolderOffer offer, {required String me}) async {
    final token = await offer._link.token();
    final id = offer._folderId;
    if (offer._key case final key?) {
      // Should the name be taken, the next sync finds another one.
      final place = FolderPlace(me: me, key: key.key, path: key.safeName);
      await _api.joinFolder(token, await _membership(id, place));
      return null;
    }
    final pair = await FolderGrant.newKeyPair();
    final place = FolderPlace(me: me, privateKey: pair.privateKey, publicKey: pair.publicKey);
    await _api.joinFolder(token, await _membership(id, place), publicKey: pair.publicKey);
    return FolderGrant.code(id, pair.publicKey);
  }

  /// Brings back a folder that was deleted on this device only. No sync may be running.
  void restoreHere(String folderId) {
    final folders = _store.loadFolders()..remove(folderId);
    _store.saveFolders(folders);
    _store.deleteFolderState(folderId);
  }
}
