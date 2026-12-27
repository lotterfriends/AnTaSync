import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'crypto.dart';
import 'file_manager.dart';
import 'files.dart';

/// What a device needs to take part in a vault. Contains the master key and the access token.
class DeviceConfig {
  const DeviceConfig({
    required this.server,
    required this.masterKey,
    required this.deviceId,
    required this.token,
    required this.deviceName,
    required this.folder,
  });

  final Uri server;
  final Uint8List masterKey;
  final String deviceId;
  final String token;
  final String deviceName;
  final String folder;

  DeviceConfig withFolder(String folder) => DeviceConfig(
    server: server,
    masterKey: masterKey,
    deviceId: deviceId,
    token: token,
    deviceName: deviceName,
    folder: folder,
  );

  Map<String, Object?> toJson() => {
    'server': '$server',
    'masterKey': encodeBase64Url(masterKey),
    'deviceId': deviceId,
    'token': token,
    'deviceName': deviceName,
    'folder': folder,
  };

  static DeviceConfig fromJson(Map<String, Object?> json) => DeviceConfig(
    server: Uri.parse(json['server'] as String),
    masterKey: decodeBase64Url(json['masterKey'] as String),
    deviceId: json['deviceId'] as String,
    token: json['token'] as String,
    deviceName: json['deviceName'] as String,
    folder: json['folder'] as String,
  );
}

/// The private directory that holds configuration and sync state.
class ConfigStore {
  ConfigStore(this.directory);

  final String directory;

  /// `$ANTASYNC_CONFIG`, or `antasync` in the user's configuration directory.
  factory ConfigStore.forDesktop() {
    final env = Platform.environment;
    final explicit = env['ANTASYNC_CONFIG'];
    if (explicit != null && explicit.isNotEmpty) return ConfigStore(p.absolute(explicit));
    final base = Platform.isWindows ? env['APPDATA']! : env['XDG_CONFIG_HOME'] ?? p.join(env['HOME']!, '.config');
    return ConfigStore(p.join(base, 'antasync'));
  }

  File get _file => File(p.join(directory, 'config.json'));
  String get statePath => p.join(directory, 'state.db');

  DeviceConfig? load() {
    if (!_file.existsSync()) return null;
    return DeviceConfig.fromJson(jsonDecode(_file.readAsStringSync()) as Map<String, Object?>);
  }

  void save(DeviceConfig config) {
    Directory(directory).createSync(recursive: true);
    setMode(directory, 7 << 6);
    write(_file, config.toJson());
  }

  /// Replaces a file in this directory as a whole.
  static void write(File file, Object json) {
    final tmp = File('${file.path}.tmp')..writeAsStringSync('');
    // Closed to others before the keys go in. Android and Windows keep the whole directory private.
    setMode(tmp.path, 6 << 6);
    tmp.writeAsStringSync(jsonEncode(json), flush: true);
    tmp.renameSync(file.path);
  }

  /// Where the shared folders are on this device.
  File get foldersFile => File(p.join(directory, 'folders.json'));

  /// The sync state of a shared folder.
  String folderStatePath(String folderId) => p.join(directory, 'folder-$folderId.db');

  /// Forgets the vault on this device. The synced files stay.
  void delete() {
    _deleteAll([_file.path, statePath, '$statePath-wal', '$statePath-shm']);
    deleteFolders();
  }

  /// Forgets the shared folders on this device.
  void deleteFolders() {
    if (!Directory(directory).existsSync()) return;
    final state = RegExp(r'^folder-[0-9a-f]{32}\.db(-wal|-shm)?$');
    _deleteAll([
      foldersFile.path,
      for (final file in Directory(directory).listSync())
        if (state.hasMatch(p.basename(file.path))) file.path,
    ]);
  }

  void deleteFolderState(String folderId) {
    final path = folderStatePath(folderId);
    _deleteAll([path, '$path-wal', '$path-shm']);
  }

  static void _deleteAll(List<String> paths) {
    for (final path in paths) {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    }
  }

  /// Refuses a folder to sync that contains this directory, or lies in it: the devices would overwrite each
  /// other's identity, and send around their access tokens.
  void checkFolder(String folder) {
    final own = _resolve(directory), other = _resolve(folder);
    if (p.equals(own, other) || p.isWithin(own, other) || p.isWithin(other, own)) {
      throw FileOperationException(FileOperationError.containsSettings);
    }
  }

  /// Follows symbolic links, also if the end of [path] does not exist yet.
  static String _resolve(String path) {
    final full = p.normalize(p.absolute(path));
    if (FileSystemEntity.typeSync(full) != FileSystemEntityType.notFound || p.dirname(full) == full) {
      return Directory(full).resolveSymbolicLinksSync();
    }
    return p.join(_resolve(p.dirname(full)), p.basename(full));
  }
}
