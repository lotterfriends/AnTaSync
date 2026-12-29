import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'api.dart';
import 'cpace.dart';
import 'crypto.dart';
import 'pairing.dart';

/// The server that the apps suggest.
const defaultServer = 'https://antasync.de';

enum PairingProblem {
  /// There is no such code (any more).
  unknownCode,

  /// Something else than the code was entered on the other device.
  wrongCode,

  /// The other device refused, or it took too long.
  ended,

  /// The connection broke after the code was used, so a new one is needed.
  interrupted,

  /// The server is too old for short codes.
  unsupported,
}

class PairingException implements Exception {
  PairingException(this.problem);
  final PairingProblem problem;
  @override
  String toString() => 'PairingException: ${problem.name}';
}

/// The nine digits that a user reads on one device and types on the other. The server only gets to know the first three,
/// by which the devices find each other.
class ShortCode {
  const ShortCode._(this.slot, this.secret);

  /// Everything but the digits is ignored. Null if there are not nine of them.
  static ShortCode? tryParse(String text) {
    if (!RegExp(r'^[\d\s-]+$').hasMatch(text)) return null;
    final digits = text.replaceAll(RegExp(r'\D'), '');
    return digits.length == 9 ? ShortCode._(digits.substring(0, 3), digits.substring(3)) : null;
  }

  final String slot, secret;

  @override
  String toString() => '$slot-${secret.substring(0, 3)}-${secret.substring(3)}';
}

const _context = 'antasync/v1/pair';

typedef _Keys = ({Uint8List request, Uint8List answer});

Future<_Keys> _keys(CPace mine, String theirs, {required String initiator, required String responder}) async {
  final key = await mine.key(
    theirs: decodeBase64Url(theirs),
    initiator: decodeBase64Url(initiator),
    responder: decodeBase64Url(responder),
  );
  return (
    request: await deriveBytes(key, utf8.encode('pair-request')),
    answer: await deriveBytes(key, utf8.encode('pair-answer')),
  );
}

String _requestContext(String id) => 'antasync/v1/pair-request\u0000$id';
String _answerContext(String id) => 'antasync/v1/pair-answer\u0000$id';

/// Waits for something from the other device. Short interruptions of the connection do not matter.
Future<T> _waitFor<T extends Object>(Future<T?> Function() ask, bool Function() isClosed) async {
  final offline = Stopwatch();
  while (true) {
    if (isClosed()) throw PairingException(PairingProblem.ended);
    try {
      final found = await ask();
      if (found != null) return found;
      offline
        ..stop()
        ..reset();
    } on OfflineException {
      if (isClosed() || offline.elapsed > const Duration(minutes: 1)) rethrow;
      offline.start();
    } on ApiException catch (e) {
      if (e.status == 404) throw PairingException(PairingProblem.ended);
      // A proxy in front of the server says so when it is not reachable for a moment.
      if (e.status < 500 || offline.elapsed > const Duration(minutes: 1)) rethrow;
      offline.start();
    }
    await Future<void>.delayed(const Duration(seconds: 1));
  }
}

/// Repeats a request whose answer may have got lost. The server must not mind getting it twice.
Future<void> _insist(Future<void> Function() send, bool Function() isClosed) => _waitFor(() async {
  await send();
  return true;
}, isClosed);

/// A short code that this device shows, to bring another one into the vault.
class PairingOffer {
  PairingOffer._(this._api, this._exchange, this._id, this.code, this.expiresAt, this._createCode);

  final Api _api;
  final CPace _exchange;
  final String _id;
  final ShortCode code;
  final DateTime expiresAt;
  final Future<PairingCode> Function() _createCode;
  _Keys? _shared;
  String? _answer;
  bool _closed = false;

  /// Takes over [api], which has to be signed in.
  static Future<PairingOffer> start(Api api, Future<PairingCode> Function() createCode) async {
    try {
      final secret = '${Random.secure().nextInt(1000000)}'.padLeft(6, '0');
      final sid = randomBytes(16);
      final id = encodeHex(sid);
      final exchange = await CPace.start(code: secret, context: _context, sid: sid);
      final (:slot, :expiresAt) = await api.createPairing(id, encodeBase64Url(exchange.share));
      final code = ShortCode.tryParse('$slot$secret');
      if (code == null) throw ApiException(200, 'not-antasync');
      return PairingOffer._(api, exchange, id, code, expiresAt, createCode);
    } on ApiException catch (e) {
      api.close();
      throw e.status == 404 ? PairingException(PairingProblem.unsupported) : e;
    } on Object {
      api.close();
      rethrow;
    }
  }

  /// Waits until the code was entered somewhere, and returns the name of that device. It gets nothing before [accept].
  Future<String> request() async {
    final reply = await _waitFor(() => _api.pairingReply(_id), () => _closed);
    try {
      final keys = await _keys(
        _exchange,
        reply.share,
        initiator: encodeBase64Url(_exchange.share),
        responder: reply.share,
      );
      final json = jsonDecode(await open(keys.request, reply.box, _requestContext(_id))) as Map<String, Object?>;
      final name = cleanDeviceName(json['name'] as String);
      _shared = keys;
      return name;
    } on Object {
      // One guess is all that a code allows, so it ends here.
      await cancel();
      throw PairingException(PairingProblem.wrongCode);
    }
  }

  /// Hands the key of the vault to the device from [request]. Can be repeated after an [OfflineException].
  Future<void> accept() async {
    var answer = _answer;
    if (answer == null) {
      final code = await _createCode();
      final json = jsonEncode({'k': encodeBase64Url(code.masterKey), 'i': code.invite});
      answer = _answer = await seal(_shared!.answer, json, _answerContext(_id));
    }
    await _insist(() => _api.answerPairing(_id, answer!), () => _closed);
  }

  /// Whether [accept] has got so far that the other device may have the key, even if it failed. Refusing is too late then.
  bool get mayHaveKey => _answer != null;

  /// Ends the waiting on this device. After [accept], the other one still gets its answer.
  void close() {
    _closed = true;
    _api.close();
  }

  /// Makes the code useless, and refuses a device that has already entered it.
  Future<void> cancel() async {
    if (_closed) return;
    try {
      await _api.endPairing(_id);
    } on Exception {
      // It ends on its own soon.
    } finally {
      close();
    }
  }
}

/// What someone calls their device, without anything that could confuse a terminal or a dialog.
String cleanDeviceName(String name) {
  final clean = name.replaceAll(RegExp(r'[\p{C}\p{Z}]+', unicode: true), ' ').trim();
  if (clean.isEmpty) return 'Unknown device';
  return clean.runes.length <= 60 ? clean : '${String.fromCharCodes(clean.runes.take(60))}…';
}

/// Gets into a vault with a short code that another device shows.
class PairingRequest {
  PairingRequest(this.server) : _api = Api(server);

  final Uri server;
  final Api _api;
  bool _closed = false;

  /// Returns what a [PairingCode] brings, once the user agrees on the other device. [onWaiting] tells that it is their turn.
  Future<PairingCode> send(ShortCode code, {required String deviceName, void Function()? onWaiting}) async {
    try {
      await _api.checkHealth();
      final (:id, :share) = await _find(code.slot);
      final CPace exchange;
      final _Keys keys;
      try {
        exchange = await CPace.start(code: code.secret, context: _context, sid: decodeHex(id));
        keys = await _keys(exchange, share, initiator: share, responder: encodeBase64Url(exchange.share));
      } on FormatException {
        throw ApiException(200, 'not-antasync');
      }
      final box = await seal(keys.request, jsonEncode({'name': deviceName}), _requestContext(id));
      try {
        final mine = encodeBase64Url(exchange.share);
        _sent = (id: id, share: mine);
        await _insist(() => _api.replyToPairing(id, mine, box), () => _closed);
      } on ApiException catch (e) {
        // Another device was faster.
        throw e.status == 409 ? PairingException(PairingProblem.ended) : e;
      }
      onWaiting?.call();
      final answer = await _waitFor(() => _api.pairingAnswer(id), () => _closed);
      try {
        final json = jsonDecode(await open(keys.answer, answer, _answerContext(id))) as Map<String, Object?>;
        final key = decodeBase64Url(json['k'] as String);
        if (key.length != 32) throw const FormatException('Wrong key length');
        return PairingCode(server: server, masterKey: key, invite: json['i'] as String);
      } on Object {
        throw PairingException(PairingProblem.wrongCode);
      }
    } on OfflineException {
      if (!isCodeUsed) rethrow;
      throw PairingException(_closed ? PairingProblem.ended : PairingProblem.interrupted);
    } on StateError {
      // What the client says when [close] was faster than the next request.
      throw PairingException(PairingProblem.ended);
    } finally {
      close();
    }
  }

  Future<({String id, String share})> _find(String slot) async {
    try {
      return await _api.findPairing(slot);
    } on AuthException {
      // An older server wants to know who asks before it says that there is nothing here.
      throw PairingException(PairingProblem.unsupported);
    } on ApiException catch (e) {
      throw e.status == 404 ? PairingException(PairingProblem.unknownCode) : e;
    }
  }

  ({String id, String share})? _sent;

  /// Whether the code was used. It must not be entered again: a manipulated server would get another guess each time.
  bool get isCodeUsed => _sent != null;

  /// Stops waiting, and tells the other device, so that it does not hand over the key any more.
  Future<void> cancel() async {
    final sent = _sent;
    if (sent != null && !_closed) {
      // The answer must not be taken any more, so the waiting ends first.
      close();
      final api = Api(server);
      try {
        await api.withdrawFromPairing(sent.id, sent.share);
      } on Exception {
        // It ends on its own soon.
      } finally {
        api.close();
      }
    }
    close();
  }

  /// Stops waiting.
  void close() {
    _closed = true;
    _api.close();
  }
}
