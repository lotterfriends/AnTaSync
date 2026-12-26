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
  });

  const Manifest.deletion({required this.path, required this.modifiedMs, required this.device})
    : size = 0,
      chunks = const [],
      deleted = true;

  /// Relative to the synced folder, with `/` between the parts.
  final String path;
  final int size;
  final int modifiedMs;
  final List<String> chunks;

  /// Name of the device that made this version.
  final String device;
  final bool deleted;

  /// Equal for equal content, because chunk ids are content hashes.
  String get content => chunks.join('.');

  String toJson() => jsonEncode({
    'path': path,
    'size': size,
    'modified': modifiedMs,
    'chunks': chunks,
    'device': device,
    if (deleted) 'deleted': true,
  });

  static Manifest fromJson(String text) {
    final json = jsonDecode(text) as Map<String, Object?>;
    return Manifest(
      path: json['path'] as String,
      size: json['size'] as int,
      modifiedMs: json['modified'] as int,
      chunks: (json['chunks'] as List<Object?>).cast<String>().toList(growable: false),
      device: json['device'] as String,
      deleted: json['deleted'] == true,
    );
  }
}

/// Names that start with this belong to AnTaSync itself and are never synced.
const reservedPrefix = '.antasync';

const _ignoredNames = {'.DS_Store', 'Thumbs.db', 'desktop.ini', '.directory'};

bool isIgnoredName(String name) => name.startsWith(reservedPrefix) || _ignoredNames.contains(name);

/// Whether a path is safe to create below the synced folder, wherever it came from.
bool isValidPath(String path, {required bool windows}) {
  if (path.isEmpty || path.contains('\u0000') || path.contains('\uFFFD')) return false;
  if (windows && path.contains(RegExp(r'[\\:]'))) return false;
  return path.split('/').every((part) => part.isNotEmpty && part != '.' && part != '..');
}
