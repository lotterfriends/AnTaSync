import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'crypto.dart';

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
    _restrict(directory, '700');
    final tmp = File('${_file.path}.tmp')..writeAsStringSync('');
    // Closed to others before the keys go in.
    _restrict(tmp.path, '600');
    tmp.writeAsStringSync(jsonEncode(config.toJson()), flush: true);
    tmp.renameSync(_file.path);
  }

  /// Forgets the vault on this device. The synced files stay.
  void delete() {
    for (final path in [_file.path, statePath, '$statePath-wal', '$statePath-shm']) {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    }
  }

  void _restrict(String path, String mode) {
    // On Android the directory is private to the app; on Windows the profile is private to the user.
    if (!Platform.isLinux && !Platform.isMacOS) return;
    final result = Process.runSync('chmod', [mode, path]);
    if (result.exitCode != 0) throw FileSystemException('Could not restrict access', path);
  }
}
