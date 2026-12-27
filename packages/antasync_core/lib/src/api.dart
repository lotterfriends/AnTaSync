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
typedef ChangePage = ({List<RemoteChange> changes, int cursor, bool more, int head, String? epoch});
typedef RemoteVersion = ({int rev, String meta, DateTime createdAt});
typedef RemoteDevice = ({String deviceId, String encName, DateTime createdAt, DateTime lastSeen});

/// A link for downloads. Without an end, [expiresAt] is null.
typedef RemoteShare = ({String shareId, String info, DateTime createdAt, DateTime? expiresAt});

/// In bytes. [old] is the part of [used] that belongs to older versions. Without a [limit] it is null.
typedef StorageUsage = ({int used, int old, int? limit});

/// Speaks the protocol of docs/PROTOCOL.md. Knows nothing about keys or plaintext.
class Api {
  Api(this.server, [this._token]) {
    _http.connectionTimeout = const Duration(seconds: 15);
    _http.userAgent = 'antasync';
  }

  final Uri server;
  final String? _token;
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
      final url = Uri.parse('$server/v1$path');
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

  /// Files changed after [since]. [epoch] is the one that came with this cursor. With [waitSeconds], an empty answer is held back until there is one.
  Future<ChangePage> changes(int since, {String? epoch, int waitSeconds = 0}) async {
    final res = await _json(
      'GET',
      '/changes?since=$since&wait=$waitSeconds${epoch == null ? '' : '&epoch=$epoch'}',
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

  /// `versioned` tells whether older versions of the file are kept. An older server does not know about that: null.
  Future<({List<RemoteVersion> versions, bool? versioned})> history(String fileId) async {
    final res = await _json('GET', '/files/$fileId/history');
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
