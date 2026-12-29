import 'dart:convert';
import 'dart:typed_data';

import 'package:webcrypto/webcrypto.dart';

/// One side of CPace, a key exchange in which both sides only share a short code (a PAKE). Suite
/// CPACE-P256_XMD:SHA-256_SSWU_NU_-SHA256 of draft-irtf-cfrg-cpace, with initiator and responder.
///
/// Whoever sits in between or takes part with a wrong code learns nothing about the right one, except that this guess was
/// wrong. The multiplications with the secret scalar are those of BoringSSL. Only the way from the code to the generator
/// is done here, and does not take the same time for each code. For a code that is used once, that gives nothing away.
class CPace {
  CPace._(this._scalar, this._sid, this.share);

  static const _dsi = 'CPaceP256_XMD:SHA-256_SSWU_NU_';

  final EcdhPrivateKey _scalar;
  final Uint8List _sid;

  /// The message for the other side: a point, uncompressed.
  final Uint8List share;

  /// Starts with the [code], a [context] that says what the key is for, and [sid], which is different each time.
  static Future<CPace> start({required String code, required String context, required Uint8List sid}) async {
    final scalar = (await EcdhPrivateKey.generateKey(EllipticCurve.p256)).privateKey;
    return withScalar(scalar, await generator(utf8.encode(code), utf8.encode(context), sid), sid);
  }

  /// With a fixed secret, for tests.
  static Future<CPace> withScalar(EcdhPrivateKey scalar, Uint8List generator, Uint8List sid) async {
    // ECDH only gives the x coordinate. Both points with it lead to the same key, so either y will do.
    final x = _toInt(await scalar.deriveBits(256, await _import(generator)));
    return CPace._(scalar, sid, _encode(x, _sqrt(_curve(x))));
  }

  /// The key that both sides have if they started with the same. Each side names both shares, first the one of the side that
  /// began. Throws a [FormatException] if [theirs] is not a point on the curve.
  Future<Uint8List> key({required Uint8List theirs, required Uint8List initiator, required Uint8List responder}) async {
    final secret = await _scalar.deriveBits(256, await _import(theirs));
    return keyOf(_sid, secret, initiator, responder);
  }

  static Future<Uint8List> keyOf(
    Uint8List sid,
    Uint8List secret,
    Uint8List initiator,
    Uint8List responder, {
    List<int> initiatorData = const [],
    List<int> responderData = const [],
  }) => Hash.sha256.digestBytes(
    _join([utf8.encode('${_dsi}_ISK'), sid, secret, initiator, initiatorData, responder, responderData]),
  );

  static Future<EcdhPublicKey> _import(Uint8List point) async {
    if (point.length != 65 || point[0] != 4) throw const FormatException('Not a point');
    return EcdhPublicKey.importRawKey(point, EllipticCurve.p256);
  }

  /// `calculate_generator` of the draft.
  static Future<Uint8List> generator(List<int> code, List<int> context, List<int> sid) async {
    final padding = 64 - (code.length + 1) - (_dsi.length + 1) - 1;
    return _encodeToCurve(
      _join([utf8.encode(_dsi), code, Uint8List(padding < 0 ? 0 : padding), context, sid]),
      utf8.encode('${_dsi}_DST'),
    );
  }

  /// `lv_cat` of the draft: each part with its length in front. One byte is enough for the length of all that is used here.
  static Uint8List _join(List<List<int>> parts) {
    final out = BytesBuilder();
    for (final part in parts) {
      if (part.length > 127) throw ArgumentError('Too long');
      out
        ..addByte(part.length)
        ..add(part);
    }
    return out.takeBytes();
  }

  // --- P256_XMD:SHA-256_SSWU_NU_ of RFC 9380 ------------------------------------------------

  static final _p = BigInt.parse('ffffffff00000001000000000000000000000000ffffffffffffffffffffffff', radix: 16);
  static final _a = _p - BigInt.from(3);
  static final _b = BigInt.parse('5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b', radix: 16);
  static final _z = _p - BigInt.from(10);

  static BigInt _curve(BigInt x) => (x * x * x + _a * x + _b) % _p;

  /// Only right if there is one. p is 3 modulo 4.
  static BigInt _sqrt(BigInt value) => value.modPow((_p + BigInt.one) >> 2, _p);

  static Future<Uint8List> _encodeToCurve(Uint8List message, Uint8List tag) async {
    final u = _toInt(await _expand(message, tag)) % _p;
    // The simplified SWU map, as in section 6.6.2.
    final zu2 = _z * u * u % _p;
    final sum = (zu2 * zu2 + zu2) % _p;
    final x1 = sum == BigInt.zero
        ? _b * (_z * _a).modInverse(_p) % _p
        : (_p - _b) * _a.modInverse(_p) * (BigInt.one + sum.modInverse(_p)) % _p;
    var x = x1, y = _sqrt(_curve(x1));
    if (y * y % _p != _curve(x1)) {
      x = zu2 * x1 % _p;
      y = _sqrt(_curve(x));
    }
    return _encode(x, y.isOdd == u.isOdd ? y : _p - y);
  }

  /// `expand_message_xmd` with SHA-256 for 48 bytes.
  static Future<Uint8List> _expand(Uint8List message, Uint8List tag) async {
    final end = [...tag, tag.length];
    final first = await Hash.sha256.digestBytes([...Uint8List(64), ...message, 0, 48, 0, ...end]);
    final second = await Hash.sha256.digestBytes([...first, 1, ...end]);
    final third = await Hash.sha256.digestBytes([for (var i = 0; i < 32; i++) first[i] ^ second[i], 2, ...end]);
    return Uint8List.fromList([...second, ...third.take(16)]);
  }

  static BigInt _toInt(Uint8List bytes) => bytes.fold(BigInt.zero, (sum, byte) => (sum << 8) | BigInt.from(byte));

  static Uint8List _encode(BigInt x, BigInt y) {
    final out = Uint8List(65)..[0] = 4;
    for (var i = 0; i < 32; i++) {
      out[32 - i] = (x >> (8 * i)).toUnsigned(8).toInt();
      out[64 - i] = (y >> (8 * i)).toUnsigned(8).toInt();
    }
    return out;
  }
}
