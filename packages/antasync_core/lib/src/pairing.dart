import 'dart:convert';
import 'dart:typed_data';

import 'package:qr/qr.dart';

import 'api.dart';
import 'crypto.dart';

/// What a new device gets from an existing one, as a QR code or as text.
///
/// Whoever sees the code can read the vault, so it must go straight from screen to camera
/// or through a channel that is itself confidential.
class PairingCode {
  const PairingCode({required this.server, required this.masterKey, required this.invite});

  static const _prefix = 'antasync1:';

  final Uri server;
  final Uint8List masterKey;
  final String invite;

  String encode() =>
      _prefix +
      encodeBase64Url(utf8.encode(jsonEncode({'s': '$server', 'k': encodeBase64Url(masterKey), 'i': invite})));

  /// Throws a [FormatException] if [text] is not a pairing code.
  static PairingCode decode(String text) {
    final trimmed = text.trim();
    if (!trimmed.startsWith(_prefix)) throw const FormatException('Not a pairing code');
    try {
      final json = jsonDecode(utf8.decode(decodeBase64Url(trimmed.substring(_prefix.length)))) as Map<String, Object?>;
      final key = decodeBase64Url(json['k'] as String);
      if (key.length != 32) throw const FormatException('Wrong key length');
      return PairingCode(server: checkServerUrl(json['s'] as String), masterKey: key, invite: json['i'] as String);
    } on TypeError {
      throw const FormatException('Incomplete pairing code');
    }
  }
}

/// What the operator of a server sends to someone they invite: a link such as `https://example.org/join/#ABCDE-…`.
/// The code stands in for the setup token. The page behind the link opens the app with `antasync:` in front of it.
class Invitation {
  const Invitation({required this.server, required this.code});

  final Uri server;
  final String code;

  /// Null if [text] is not such a link.
  static Invitation? tryParse(String text) {
    final match = RegExp(r'^\s*(?:antasync:)?(https?://[^\s#?]+)/join/?#([A-Za-z2-7-]+)\s*$').firstMatch(text);
    if (match == null) return null;
    try {
      return Invitation(server: checkServerUrl(match[1]!), code: match[2]!.toUpperCase());
    } on FormatException {
      return null;
    }
  }
}

/// The modules of a QR code for [text], row by row. True is dark.
List<List<bool>> qrModules(String text) {
  final image = QrImage(QrCode(payload: QrPayload.fromString(text), errorCorrectLevel: QrErrorCorrectLevel.low));
  return List.generate(
    image.moduleCount,
    (row) => List.generate(image.moduleCount, (column) => image.isDark(row, column), growable: false),
    growable: false,
  );
}
