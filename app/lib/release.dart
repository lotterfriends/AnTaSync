/// The kinds of packages with which the app is installed, each with its name in a release. See .github/workflows/ci.yml.
enum PackageKind {
  apk('antasync-android.apk'),
  appImage('antasync-linux-x86_64.AppImage'),
  deb('antasync-linux-x86_64.deb'),
  tar('antasync-linux-x86_64.tar.gz'),
  windowsSetup('antasync-windows-x64-setup.exe'),
  dmg('antasync-macos.dmg');

  const PackageKind(this.file);
  final String file;
}

/// Something went wrong with an update, in words for the user.
class UpdateException implements Exception {
  UpdateException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// A package in a release of the project on GitHub.
class ReleasePackage {
  const ReleasePackage({
    required this.kind,
    required this.version,
    required this.size,
    required this.sha256,
    required this.url,
  });

  static const repository = 'lotterfriends/AnTaSync';

  /// Where GitHub describes the latest release. Drafts and pre-releases do not count.
  static final latest = Uri.parse('https://api.github.com/repos/$repository/releases/latest');

  static final _tag = RegExp(r'^v(\d+\.\d+\.\d+)$');
  static final _digest = RegExp(r'^sha256:([0-9a-f]{64})$');

  final PackageKind kind;
  final String version;
  final int size;

  /// In lower case hexadecimal digits.
  final String sha256;
  final Uri url;

  /// The version of a release, or null if it is none that the app knows how to handle.
  static String? versionOf(Object? release) => switch (release) {
    {'tag_name': final String tag} => _tag.firstMatch(tag)?[1],
    _ => null,
  };

  /// Finds the package of one kind in what GitHub answers at [latest]. Null if there is none that can be checked, for
  /// example because the release was just created and its packages are still being built.
  static ReleasePackage? find(Object? release, PackageKind kind) {
    if (release case {'assets': final List<Object?> assets}) {
      final version = versionOf(release);
      if (version == null) return null;
      for (final asset in assets) {
        if (asset case {'name': final String name, 'size': final int size, 'digest': final String digest}
            when name == kind.file && size > 0) {
          final sha256 = _digest.firstMatch(digest)?[1];
          if (sha256 != null) return ReleasePackage._(kind, version, size, sha256);
        }
      }
    }
    return null;
  }

  /// Not taken from the answer, so that it always leads to the project.
  ReleasePackage._(this.kind, this.version, this.size, this.sha256)
    : url = Uri.parse('https://github.com/$repository/releases/download/v$version/${kind.file}');

  /// Null if what was saved is for another kind, because the app was installed in another way since then.
  static ReleasePackage? fromJson(Object? json, PackageKind kind) => switch (json) {
    {
      'file': final String file,
      'version': final String version,
      'size': final int size,
      'sha256': final String sha256,
    } =>
      find({
        'tag_name': 'v$version',
        'assets': [
          {'name': file, 'size': size, 'digest': 'sha256:$sha256'},
        ],
      }, kind),
    _ => null,
  };

  Map<String, Object?> toJson() => {'file': kind.file, 'version': version, 'size': size, 'sha256': sha256};

  bool isNewerThan(String other) => compareVersions(version, other) > 0;
}

/// Compares versions such as 1.10.0 and 1.9.3 number by number.
int compareVersions(String a, String b) {
  List<int> parts(String version) => [for (final part in version.split('+').first.split('.')) int.tryParse(part) ?? 0];
  final x = parts(a), y = parts(b);
  for (var i = 0; i < x.length || i < y.length; i++) {
    final difference = (i < x.length ? x[i] : 0) - (i < y.length ? y[i] : 0);
    if (difference != 0) return difference.sign;
  }
  return 0;
}
