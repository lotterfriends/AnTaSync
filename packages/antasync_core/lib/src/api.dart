import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// The server answered, but not with what was asked for.
class ApiException implements Exception {
  ApiException(this.status, this.code, [this.body = const {}]);
  final int status;
  final String code;
  final Map<String, Object?> body;
  @override
  String toString() => 'ApiException: $status $code';
}

/// The server does not know this device (any more).
class AuthException extends ApiException {
  AuthException() : super(401, 'unauthorized');
}

/// The operator of the server has not let the vault in yet, or has locked it.
class NotApprovedException extends ApiException {
  NotApprovedException(Map<String, Object?> body) : super(403, 'not-approved', body);

  /// The part of the vault id that the operator sees.
  String get shortVaultId => switch (body['vaultId']) {
    final String id when id.length >= 8 => id.substring(0, 8),
    _ => '',
  };
}

/// The server could not be reached.
class OfflineException implements Exception {
  OfflineException(this.cause);
  final Object cause;
  @override
  String toString() => 'OfflineException: $cause';
}

/// Parses a server address. Throws a [FormatException] if it is not a plain http(s) URL.
Uri checkServerUrl(String text) {
  final url = Uri.parse(text.trim());
  if (!(url.isScheme('https') || url.isScheme('http')) || url.host.isEmpty) {
    throw FormatException('Not an http(s) address', text);
  }
  if (url.hasQuery || url.hasFragment || url.userInfo.isNotEmpty) {
    throw FormatException('Only host, port and path are allowed', text);
  }
  return url.replace(path: url.path.replaceAll(RegExp(r'/+$'), ''));
}

/// Whether the access token would cross a network without TLS.
bool isPlainHttp(Uri server) =>
    server.isScheme('http') &&
    !(server.host == 'localhost' || (InternetAddress.tryParse(server.host)?.isLoopback ?? false));

typedef RemoteChange = ({String fileId, int rev, int seq, String meta});
typedef ChangePage = ({List<RemoteChange> changes, int cursor, bool more, int head, String? epoch, String? folders});
typedef RemoteVersion = ({int rev, String meta, DateTime createdAt});
typedef RemoteDevice = ({String deviceId, String encName, DateTime createdAt, DateTime lastSeen});

/// A link for downloads. Without an end, [expiresAt] is null.
typedef RemoteShare = ({String shareId, String info, DateTime createdAt, DateTime? expiresAt});
typedef RemoteFolder = ({
  String folderId,
  String memberId,
  bool owner,
  bool active,
  String sealed,
  String grant,
  int waiting,
});
typedef RemoteMembership = ({String memberId, String sealed, String encName});
typedef RemoteMember = ({String memberId, bool owner, bool active, String encName, String publicKey, String email});
typedef RemoteFolderInvite = ({String id, String email, DateTime expiresAt});

/// In bytes. [old] is the part of [used] that belongs to older versions. Without a [limit] it is null.
typedef StorageUsage = ({int used, int old, int? limit});

/// Speaks the protocol of docs/PROTOCOL.md. Knows nothing about keys or plaintext.
class Api {
  Api(this.server, [this._token, this._folderId]) {
    _http.connectionTimeout = const Duration(seconds: 15);
    _http.userAgent = 'antasync';
  }

  final Uri server;
  final String? _token;

  /// The shared folder that all requests about files are for, or null for the vault itself.
  final String? _folderId;
  final _http = HttpClient();

  void close() => _http.close(force: true);

  Future<Uint8List> _send(
    String method,
    String path, {
    Object? json,
    Uint8List? bytes,
    String? token,
    Duration timeout = const Duration(minutes: 2),
  }) async {
    HttpClientRequest? request;
    try {
      final url = Uri.parse('$server/v1${_folderId == null ? '' : '/folders/$_folderId'}$path');
      return await () async {
        final req = request = await _http.openUrl(method, url);
        // A redirect must not carry the token to another host.
        req.followRedirects = false;
        final auth = token ?? _token;
        if (auth != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $auth');
        final data = bytes ?? (json == null ? null : utf8.encode(jsonEncode(json)));
        if (data != null) {
          req.headers.contentType = bytes == null ? ContentType.json : ContentType.binary;
          req.contentLength = data.length;
          req.add(data);
        }
        final res = await req.close();
        final body = BytesBuilder(copy: false);
        await res.forEach(body.add);
        if (res.statusCode >= 200 && res.statusCode < 300) return body.takeBytes();
        throw _error(res.statusCode, body.takeBytes());
      }().timeout(timeout);
    } on ApiException {
      rethrow;
    } on TimeoutException catch (e) {
      request?.abort();
      throw OfflineException(e);
    } on IOException catch (e) {
      throw OfflineException(e);
    }
  }

  ApiException _error(int status, Uint8List body) {
    if (status == 401) return AuthException();
    try {
      final json = jsonDecode(utf8.decode(body)) as Map<String, Object?>;
      if (json['error'] == 'not-approved') return NotApprovedException(json);
      return ApiException(status, json['error'] as String? ?? 'unknown', json);
    } on Object {
      return ApiException(status, 'unknown');
    }
  }

  Future<Map<String, Object?>> _json(
    String method,
    String path, {
    Object? json,
    String? token,
    Duration timeout = const Duration(minutes: 2),
  }) async {
    final body = await _send(method, path, json: json, token: token, timeout: timeout);
    try {
      return jsonDecode(utf8.decode(body)) as Map<String, Object?>;
    } on Object {
      throw ApiException(200, 'not-antasync');
    }
  }

  Future<void> checkHealth() async {
    final health = await _json('GET', '/health', timeout: const Duration(seconds: 20));
    if (health['name'] != 'antasync') throw ApiException(200, 'not-antasync');
    if (health['protocol'] != 1) throw ApiException(200, 'protocol-mismatch');
  }

  /// Returns the access token of the device, like [join].
  Future<String> createVault(String setupToken, String vaultId, String deviceId, String encName) async {
    final res = await _json(
      'POST',
      '/vaults',
      token: setupToken,
      json: {'vaultId': vaultId, 'deviceId': deviceId, 'encName': encName},
    );
    return res['token'] as String;
  }

  Future<String> join(String invite, String vaultId, String deviceId, String encName) async {
    final json = {'invite': invite, 'vaultId': vaultId, 'deviceId': deviceId, 'encName': encName};
    return (await _json('POST', '/join', json: json))['token'] as String;
  }

  Future<({String invite, DateTime expiresAt})> createInvite() async {
    final res = await _json('POST', '/invites');
    return (invite: res['invite'] as String, expiresAt: _time(res['expiresAt']));
  }

  // --- Pairing with a short code --------------------------------------------------------------

  static const _pairingWait = 30;

  Future<({String slot, DateTime expiresAt})> createPairing(String id, String share) async {
    final res = await _json('POST', '/pairings', json: {'pairingId': id, 'share': share});
    return (slot: res['slot'] as String, expiresAt: _time(res['expiresAt']));
  }

  /// Waits a while for the new device. Null if it has not replied yet.
  Future<({String share, String box})?> pairingReply(String id) async {
    final res = await _json('GET', '/pairings/$id/reply?wait=$_pairingWait', timeout: _pairingTimeout);
    return switch (res['reply']) {
      {'share': final String share, 'box': final String box} => (share: share, box: box),
      _ => null,
    };
  }

  Future<void> answerPairing(String id, String box) => _send('PUT', '/pairings/$id/answer', json: {'box': box});

  Future<void> endPairing(String id) => _send('DELETE', '/pairings/$id', timeout: const Duration(seconds: 10));

  Future<({String id, String share})> findPairing(String slot) async {
    final res = await _json('GET', '/pair/$slot');
    return (id: res['pairingId'] as String, share: res['share'] as String);
  }

  Future<void> replyToPairing(String id, String share, String box) =>
      _send('PUT', '/pair/$id/reply', json: {'share': share, 'box': box});

  Future<void> withdrawFromPairing(String id, String share) =>
      _send('DELETE', '/pair/$id', json: {'share': share}, timeout: const Duration(seconds: 10));

  /// Waits a while for the user to agree. Null if they have not yet.
  Future<String?> pairingAnswer(String id) async =>
      (await _json('GET', '/pair/$id/answer?wait=$_pairingWait', timeout: _pairingTimeout))['box'] as String?;

  static const _pairingTimeout = Duration(seconds: _pairingWait + 15);

  Future<List<RemoteDevice>> devices() async {
    final res = await _json('GET', '/devices');
    return [
      for (final d in _maps(res['devices']))
        (
          deviceId: d['deviceId'] as String,
          encName: d['encName'] as String,
          createdAt: _time(d['createdAt']),
          lastSeen: _time(d['lastSeen']),
        ),
    ];
  }

  Future<void> deleteVault(String vaultId) =>
      _send('DELETE', '/vault', json: {'vaultId': vaultId}, timeout: const Duration(minutes: 10));

  Future<void> removeDevice(String deviceId) => _send('DELETE', '/devices/$deviceId');

  /// Files changed after [since]. [epoch] is the one that came with this cursor. [folders] is the tag of the shared folders
  /// that are known, which also ends the waiting when it changes. With [waitSeconds], an empty answer is held back until there is one.
  Future<ChangePage> changes(int since, {String? epoch, int waitSeconds = 0, String? folders}) async {
    final res = await _json(
      'GET',
      '/changes?since=$since&wait=$waitSeconds${epoch == null ? '' : '&epoch=$epoch'}${folders == null ? '' : '&folders=$folders'}',
      timeout: Duration(seconds: 120 + waitSeconds),
    );
    return (
      changes: [
        for (final c in _maps(res['changes']))
          (fileId: c['fileId'] as String, rev: c['rev'] as int, seq: c['seq'] as int, meta: c['meta'] as String),
      ],
      cursor: res['cursor'] as int,
      more: res['more'] as bool,
      head: res['head'] as int,
      epoch: res['epoch'] as String?,
      folders: res['folders'] as String?,
    );
  }

  /// The current version of a file.
  Future<RemoteChange> file(String fileId) async {
    final res = await _json('GET', '/files/$fileId');
    return (fileId: fileId, rev: res['rev'] as int, seq: res['seq'] as int, meta: res['meta'] as String);
  }

  Future<void> commit(String fileId, {required int baseRev, required String meta, required List<String> chunks}) =>
      // Without older versions, the server also deletes the chunks of the one before.
      _json(
        'PUT',
        '/files/$fileId',
        json: {'baseRev': baseRev, 'meta': meta, 'chunks': chunks},
        timeout: const Duration(minutes: 10),
      );

  /// Deletes everything but the current version of a file.
  Future<void> forgetHistory(String fileId) =>
      _send('DELETE', '/files/$fileId/history', timeout: const Duration(minutes: 10));

  // --- Shared folders -----------------------------------------------------------------------

  /// The folders the vault takes part in. Null if the server is too old for that.
  Future<({List<RemoteFolder> folders, String tag})?> folders() async {
    final Map<String, Object?> res;
    try {
      res = await _json('GET', '/folders');
    } on ApiException catch (e) {
      if (e.status == 404) return null;
      rethrow;
    }
    return (
      folders: [
        for (final f in _maps(res['folders']))
          (
            folderId: f['folderId'] as String,
            memberId: f['memberId'] as String,
            owner: f['owner'] as bool,
            active: f['active'] as bool,
            sealed: f['sealed'] as String,
            grant: f['grant'] as String,
            waiting: f['waiting'] as int,
          ),
      ],
      tag: res['tag'] as String,
    );
  }

  Future<void> createFolder(String folderId, RemoteMembership me) =>
      _send('POST', '/folders', json: {'folderId': folderId, ..._membership(me)});

  /// Fails with 409 if another device has changed it since [before].
  Future<void> updateFolder(
    String folderId, {
    required String before,
    required String sealed,
    required String encName,
  }) => _send('PUT', '/folders/$folderId', json: {'before': before, 'sealed': sealed, 'encName': encName});

  /// Ends the sharing for all if the vault is the owner, or else only for the vault itself.
  Future<void> leaveFolder(String folderId) =>
      _send('DELETE', '/folders/$folderId', timeout: const Duration(minutes: 10));

  Future<({List<RemoteMember> members, List<RemoteFolderInvite> invites})> folderMembers(String folderId) async {
    final res = await _json('GET', '/folders/$folderId/members');
    return (
      members: [
        for (final m in _maps(res['members']))
          (
            memberId: m['memberId'] as String,
            owner: m['owner'] as bool,
            active: m['active'] as bool,
            encName: m['encName'] as String,
            publicKey: m['publicKey'] as String,
            email: m['email'] as String,
          ),
      ],
      invites: [
        for (final i in _maps(res['invites']))
          (id: i['id'] as String, email: i['email'] as String, expiresAt: _time(i['expiresAt'])),
      ],
    );
  }

  Future<void> admitMember(String folderId, String memberId, {required String publicKey, required String grant}) =>
      _send('PUT', '/folders/$folderId/members/$memberId', json: {'publicKey': publicKey, 'grant': grant});

  Future<void> removeMember(String folderId, String memberId) =>
      _send('DELETE', '/folders/$folderId/members/$memberId');

  Future<void> createFolderLink(String folderId, {required String token, required String box, required int days}) =>
      _send('POST', '/folders/$folderId/invites', json: {'token': token, 'box': box, 'days': days});

  Future<void> inviteToFolder(String folderId, String email) =>
      _send('POST', '/folders/$folderId/invites', json: {'email': email, 'server': '$server'});

  Future<void> removeFolderInvite(String folderId, String id) => _send('DELETE', '/folders/$folderId/invites/$id');

  /// With an empty `box`, the invitation came by email.
  Future<({String folderId, String box})> openFolderInvite(String token) async {
    final res = await _json('POST', '/folder-invites', json: {'token': token});
    return (folderId: res['folderId'] as String, box: res['box'] as String);
  }

  Future<void> joinFolder(String token, RemoteMembership me, {String? publicKey}) =>
      _send('PUT', '/folder-invites', json: {'token': token, ..._membership(me), 'publicKey': ?publicKey});

  static Map<String, Object?> _membership(RemoteMembership me) => {
    'memberId': me.memberId,
    'sealed': me.sealed,
    if (me.encName.isNotEmpty) 'encName': me.encName,
  };

  // --- Files of a vault or a shared folder --------------------------------------------------

  /// `versioned` tells whether older versions of the file are kept. An older server does not know about that: null.
  /// The newest versions, at most 100, or the newest of those before the revision [before].
  Future<({List<RemoteVersion> versions, bool? versioned})> history(String fileId, {int? before}) async {
    final res = await _json('GET', '/files/$fileId/history${before == null ? '' : '?before=$before'}');
    return (
      versions: [
        for (final v in _maps(res['versions']))
          (rev: v['rev'] as int, meta: v['meta'] as String, createdAt: _time(v['createdAt'])),
      ],
      versioned: res['versioned'] as bool?,
    );
  }

  /// Deletes the older versions of the file if [versioned] is false, which can take a while.
  Future<void> setVersioned(String fileId, bool versioned) =>
      _send('PUT', '/files/$fileId/versioned', json: {'versioned': versioned}, timeout: const Duration(minutes: 10));

  /// With the bytes that still fit into the vault, or null if there is no limit.
  Future<({List<String> missing, int? free})> missingChunks(List<String> ids) async {
    final res = await _json('POST', '/chunks/missing', json: {'ids': ids});
    return (missing: (res['missing'] as List<Object?>).cast<String>(), free: res['free'] as int?);
  }

  Future<StorageUsage> usage() async {
    final res = await _json('GET', '/usage');
    return (used: res['used'] as int, old: res['old'] as int, limit: res['limit'] as int?);
  }

  Future<void> deleteOldVersions() => _send('DELETE', '/history', timeout: const Duration(minutes: 10));

  Future<List<RemoteShare>> shares() async {
    final res = await _json('GET', '/shares');
    return [
      for (final s in _maps(res['shares']))
        (
          shareId: s['shareId'] as String,
          info: s['info'] as String,
          createdAt: _time(s['createdAt']),
          expiresAt: s['expiresAt'] == null ? null : _time(s['expiresAt']),
        ),
    ];
  }

  Future<void> createShare(
    String shareId, {
    required String info,
    required String content,
    required List<String> chunks,
    DateTime? expiresAt,
  }) => _send(
    'POST',
    '/shares',
    json: {
      'shareId': shareId,
      'info': info,
      'content': content,
      'chunks': chunks,
      'expiresAt': expiresAt?.millisecondsSinceEpoch,
    },
    timeout: const Duration(minutes: 10),
  );

  Future<void> deleteShare(String shareId) => _send('DELETE', '/shares/$shareId', timeout: const Duration(minutes: 10));

  Future<void> putChunk(String id, Uint8List sealed) =>
      _send('PUT', '/chunks/$id', bytes: sealed, timeout: const Duration(minutes: 10));

  Future<Uint8List> getChunk(String id) => _send('GET', '/chunks/$id', timeout: const Duration(minutes: 10));
}

Iterable<Map<String, Object?>> _maps(Object? list) => (list as List<Object?>).cast<Map<String, Object?>>();

DateTime _time(Object? ms) => DateTime.fromMillisecondsSinceEpoch(ms as int);
