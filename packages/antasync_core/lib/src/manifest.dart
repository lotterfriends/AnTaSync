import 'dart:convert';

/// One version of a file, as the devices see it. The server only gets this encrypted.
class Manifest {
  const Manifest({
    required this.path,
    required this.size,
    required this.modifiedMs,
    required this.chunks,
    required this.device,
    this.deleted = false,
    this.versioned = true,
    this.extra = const {},
  });

  const Manifest.deletion({required this.path, required this.modifiedMs, required this.device, this.versioned = true})
    : size = 0,
      chunks = const [],
      deleted = true,
      extra = const {};

  /// Relative to the synced folder, with `/` between the parts.
  final String path;
  final int size;
  final int modifiedMs;
  final List<String> chunks;

  /// Name of the device that made this version.
  final String device;
  final bool deleted;

  /// Whether the server keeps older versions. Belongs to the path, and also outlives a deletion.
  final bool versioned;

  /// Fields of a newer version of the protocol. They are kept when this device changes the file.
  final Map<String, Object?> extra;

  static const _known = {'path', 'size', 'modified', 'chunks', 'device', 'deleted', 'versioned'};

  /// Equal for equal content, because chunk ids are content hashes.
  String get content => chunks.join('.');

  bool sameContent(Manifest other) => deleted == other.deleted && size == other.size && content == other.content;

  /// The same content, with older versions kept or not, as decided on [device].
  Manifest withVersioned(bool versioned, {required String device}) => Manifest(
    path: path,
    size: size,
    modifiedMs: modifiedMs,
    chunks: chunks,
    device: device,
    versioned: versioned,
    extra: extra,
  );

  String toJson() => jsonEncode({
    ...extra,
    'path': path,
    'size': size,
    'modified': modifiedMs,
    'chunks': chunks,
    'device': device,
    if (deleted) 'deleted': true,
    if (!versioned) 'versioned': false,
  });

  /// Throws a [FormatException] if a field is missing or of another kind.
  static Manifest fromJson(String text) {
    try {
      final json = jsonDecode(text) as Map<String, Object?>;
      return Manifest(
        path: json['path'] as String,
        size: json['size'] as int,
        modifiedMs: json['modified'] as int,
        chunks: (json['chunks'] as List<Object?>).cast<String>().toList(growable: false),
        device: json['device'] as String? ?? '?',
        deleted: json['deleted'] == true,
        versioned: json['versioned'] != false,
        extra: {
          for (final MapEntry(:key, :value) in json.entries)
            if (!_known.contains(key)) key: value,
        },
      );
    } on TypeError {
      throw const FormatException('Unexpected metadata');
    }
  }
}

/// Names that start with this belong to AnTaSync itself and are never synced.
const reservedPrefix = '.antasync';

const _ignoredNames = {'.DS_Store', 'Thumbs.db', 'desktop.ini', '.directory'};

bool isIgnoredName(String name) => name.startsWith(reservedPrefix) || _ignoredNames.contains(name);

/// What Windows does not allow in names, or would silently change: it drops dots and spaces at the end, and `con.txt`
/// is a device.
final _badOnWindows = RegExp(
  r'[\x00-\x1f<>:"\\|?*]|[. ]$|^(con|prn|aux|nul|conin\$|conout\$|(com|lpt)[0-9¹²³]) *(\.|$)',
  caseSensitive: false,
);

/// Whether a path is safe to create below the synced folder, wherever it came from.
bool isValidPath(String path, {required bool windows}) {
  if (path.isEmpty || path.contains('\u0000') || path.contains('\uFFFD')) return false;
  return path
      .split('/')
      .every((part) => part.isNotEmpty && part != '.' && part != '..' && !(windows && _badOnWindows.hasMatch(part)));
}
