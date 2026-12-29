import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'desktop.dart';
import 'release.dart';

/// Downloads the packages of a release, checks them and installs them, each kind in its own way:
///
/// - Android: the installer of the system gets the APK, and asks the user.
/// - AppImage: the new file takes the place of the old one.
/// - .deb: `pkexec` installs it, which asks for the password.
/// - .tar.gz: its install.sh runs, as the first time.
/// - Windows: the installer runs without questions once the app has ended.
/// - macOS: the browser downloads the disk image, and the user replaces the app.
class Installer {
  Installer() : this.of(_detect());

  @visibleForTesting
  Installer.of(this.kind);

  /// How this app was installed. Null if it cannot be updated, such as one that was just built.
  final PackageKind? kind;

  /// Read at the start, because Linux later names a file that is already replaced differently.
  final String _program = Platform.resolvedExecutable;

  static const _timeout = Duration(seconds: 20);

  /// A download that stands still for this long is given up.
  static const _stalled = Duration(seconds: 60);

  /// A download is given up when it fails this often in a row without getting any further.
  static const _attempts = 3;

  @visibleForTesting
  Duration retryDelay = const Duration(seconds: 2);

  static const _prefix = 'antasync-update-';

  Directory? _temp;

  /// Whether the browser downloads the package, and the user installs it.
  bool get byHand => kind == PackageKind.dmg;

  static PackageKind? _detect() {
    if (!kReleaseMode) return null;
    final program = Platform.resolvedExecutable;
    if (Platform.isAndroid) return PackageKind.apk;
    if (Platform.isMacOS) return program.contains('/build/macos/') ? null : PackageKind.dmg;
    // The uninstaller is there only after an installation.
    if (Platform.isWindows) {
      return File(p.join(p.dirname(program), 'unins000.exe')).existsSync() ? PackageKind.windowsSetup : null;
    }
    return Abi.current() == Abi.linuxX64 ? linuxKind(program, Platform.environment) : null;
  }

  @visibleForTesting
  static PackageKind? linuxKind(String program, Map<String, String> environment) {
    if (program == '/usr/lib/antasync/app/antasync') return PackageKind.deb;
    // Where packaging/linux/install.sh puts it.
    final data = switch (environment['XDG_DATA_HOME']) {
      final home? when home.isNotEmpty => home,
      _ => p.join(environment['HOME'] ?? '/', '.local', 'share'),
    };
    final installed = File(p.join(data, 'antasync', 'app', 'antasync'));
    // The path of the running program has no links in it any more.
    if (installed.existsSync() && installed.resolveSymbolicLinksSync() == program) return PackageKind.tar;
    // Another AppImage may have started this app, and leaves the same variables behind.
    if (environment case {'APPIMAGE': final image, 'APPDIR': final mount} when image.isNotEmpty && mount.isNotEmpty) {
      final folder = Directory(mount);
      if (folder.existsSync() && p.isWithin(folder.resolveSymbolicLinksSync(), program)) return PackageKind.appImage;
    }
    return null;
  }

  /// Asks GitHub for the latest release.
  Future<Object?> fetchLatest([Uri? url]) => _explain(() async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      final request = await client.getUrl(url ?? ReleasePackage.latest).timeout(_timeout);
      request.headers
        ..set(HttpHeaders.acceptHeader, 'application/vnd.github+json')
        ..set('X-GitHub-Api-Version', '2022-11-28');
      final response = await request.close().timeout(_timeout);
      switch (response.statusCode) {
        case HttpStatus.ok:
          break;
        case HttpStatus.forbidden || HttpStatus.tooManyRequests:
          // Without an account, GitHub answers 60 times an hour for each address.
          throw UpdateException('GitHub was asked too often from your network. Please try again later.');
        case final status:
          throw UpdateException('GitHub reports an error ($status).');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(_timeout)) {
        bytes.add(chunk);
        if (bytes.length > 4 << 20) throw UpdateException('GitHub sent an unexpected answer.');
      }
      return jsonDecode(utf8.decode(bytes.takeBytes()));
    } on FormatException {
      throw UpdateException('GitHub sent an unexpected answer.');
    } finally {
      client.close(force: true);
    }
  });

  /// Downloads [package], unless it is already there, and returns the path of the file. It is exactly the one that the
  /// release names. Goes on where it was if the connection is interrupted.
  Future<String> download(ReleasePackage package, void Function(double progress) onProgress, {Uri? from}) =>
      _explain(() async {
        final target = File(await _target(package));
        if (await target.exists() &&
            await target.length() == package.size &&
            '${await sha256.bind(target.openRead()).first}' == package.sha256) {
          return target.path;
        }
        await target.parent.create(recursive: true);
        final part = File('${target.path}.part');
        RandomAccessFile? out;
        try {
          final file = out = await part.open(mode: FileMode.write);
          var digest = _LastDigest();
          var hash = sha256.startChunkedConversion(digest);
          var received = 0, percent = -1, failures = 0;
          while (true) {
            final before = received;
            final client = HttpClient()..connectionTimeout = _timeout;
            try {
              final request = await client.getUrl(from ?? package.url).timeout(_timeout);
              if (received > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$received-');
              final response = await request.close().timeout(_timeout);
              if (received > 0 && response.statusCode == HttpStatus.ok) {
                // It comes from the beginning again.
                digest = _LastDigest();
                hash = sha256.startChunkedConversion(digest);
                received = 0;
                await file.setPosition(0);
                await file.truncate(0);
              } else if (response.statusCode != (received > 0 ? HttpStatus.partialContent : HttpStatus.ok)) {
                throw UpdateException('The download failed (error ${response.statusCode}).');
              }
              await for (final chunk in response.timeout(_stalled)) {
                received += chunk.length;
                if (received > package.size) break;
                hash.add(chunk);
                await file.writeFrom(chunk);
                final next = received * 100 ~/ package.size;
                if (next == percent) continue;
                percent = next;
                onProgress(received / package.size);
              }
              break;
            } on Exception catch (e) {
              if (e is! IOException && e is! TimeoutException || e is FileSystemException) rethrow;
              if (received >= package.size) break;
              // Android freezes the app soon after the user leaves it, or turns the screen off, and that ends the
              // connection. A phone also changes between Wi-Fi and mobile data. What is there already can stay.
              failures = received > before ? 0 : failures + 1;
              if (failures == _attempts) rethrow;
            } finally {
              client.close(force: true);
            }
            if (kind == PackageKind.apk) await untilVisible();
            await Future<void>.delayed(retryDelay);
          }
          hash.close();
          await file.close();
          out = null;
          if (received != package.size || '${digest.value}' != package.sha256) {
            throw UpdateException('The download is damaged. Please try again.');
          }
          await part.rename(target.path);
          return target.path;
        } finally {
          await out?.close();
          if (await part.exists()) await part.delete();
        }
      });

  /// Waits until the user is in the app. Android gives it no network in the background, and silently ignores it when it
  /// wants to open the installer.
  static Future<void> untilVisible() async {
    bool hidden(AppLifecycleState? state) => state != null && state != AppLifecycleState.resumed;
    if (!hidden(WidgetsBinding.instance.lifecycleState)) return;
    final visible = Completer<void>();
    final listener = AppLifecycleListener(onResume: visible.complete);
    await visible.future;
    listener.dispose();
  }

  /// Puts the downloaded package in the place of the installed one. On Windows, that only happens in [restart].
  Future<void> install(String path) => _explain(() async {
    switch (kind!) {
      case PackageKind.apk:
        await const MethodChannel('antasync/open').invokeMethod<void>('install', path);
      case PackageKind.appImage:
        await _run('chmod', ['755', path]);
        // In one step. The running app keeps the old file open.
        await File(path).rename(await _appImage());
      case PackageKind.deb:
        await _installDeb(path);
      case PackageKind.tar:
        await _run('tar', ['-xzf', path, '-C', p.dirname(path)]);
        await _run('sh', [p.join(p.dirname(path), p.basename(path).replaceFirst('.tar.gz', ''), 'install.sh')]);
      case PackageKind.windowsSetup:
        break;
      case PackageKind.dmg:
        throw StateError('Installed by hand');
    }
  });

  /// Starts the new version as soon as this process has ended, for which the caller has to see. Until then, a second
  /// start would only bring up the window of this one.
  Future<void> restart(String path) => _explain(() async {
    switch (kind!) {
      case PackageKind.windowsSetup:
        await startWindowsSetup(path, _program, pid);
      case PackageKind.appImage:
        await startAfter(pid, await _appImage());
      case PackageKind.deb || PackageKind.tar:
        await startAfter(pid, _program);
      case PackageKind.apk || PackageKind.dmg:
        break;
    }
  });

  /// Removes what earlier updates left behind.
  Future<void> cleanUp() async {
    try {
      switch (kind) {
        case PackageKind.apk:
          final folder = Directory(p.join((await getTemporaryDirectory()).path, 'updates'));
          if (await folder.exists()) await folder.delete(recursive: true);
        case PackageKind.appImage:
          final update = '${await _appImage()}.update';
          for (final file in [File(update), File('$update.part')]) {
            if (await file.exists()) await file.delete();
          }
        case PackageKind.deb || PackageKind.tar || PackageKind.windowsSetup:
          await for (final entry in Directory.systemTemp.list(followLinks: false)) {
            if (!p.basename(entry.path).startsWith(_prefix)) continue;
            try {
              await entry.delete(recursive: true);
            } on FileSystemException {
              // It belongs to another user.
            }
          }
        case PackageKind.dmg || null:
          break;
      }
    } on Exception catch (e) {
      debugPrint('Old updates are still there: $e');
    }
  }

  /// If the user starts it through a link, the file behind it is the one to replace.
  Future<String> _appImage() => File(Platform.environment['APPIMAGE']!).resolveSymbolicLinks();

  Future<String> _target(ReleasePackage package) async {
    switch (kind!) {
      case PackageKind.apk:
        // The only folder that res/xml/shared_files.xml lets the installer read from.
        return p.join((await getTemporaryDirectory()).path, 'updates', package.kind.file);
      case PackageKind.appImage:
        // On the same drive, so that it can take the place of the old one in one step.
        return '${await _appImage()}.update';
      default:
        // Only this user can get into it, so nobody can swap the file before it is installed.
        final folder = _temp ??= await Directory.systemTemp.createTemp(_prefix);
        return p.join(folder.path, package.kind.file);
    }
  }

  static Future<void> _installDeb(String path) async {
    final ProcessResult result;
    try {
      result = await Process.run('pkexec', ['env', 'DEBIAN_FRONTEND=noninteractive', 'apt-get', 'install', '-y', path]);
    } on ProcessException {
      throw UpdateException(
        'The program “pkexec” is missing. You can install the package yourself: sudo apt install $path',
      );
    }
    switch (result.exitCode) {
      case 0:
        return;
      case 126 || 127:
        throw UpdateException('The installation was not allowed.');
      default:
        throw UpdateException('The installation failed. ${_lastLine(result)}');
    }
  }

  static Future<void> _run(String program, List<String> arguments) async {
    final result = await Process.run(program, arguments);
    if (result.exitCode != 0) throw UpdateException('The installation failed. ${_lastLine(result)}');
  }

  static String _lastLine(ProcessResult result) => '${result.stderr}'.trim().split('\n').last;

  /// Starts [program] on Linux once the process [pid] has ended.
  @visibleForTesting
  static Future<void> startAfter(int pid, String program) => Process.start(
    '/bin/sh',
    // Gives up after ten minutes, if something keeps the app from ending.
    [
      '-c',
      r'i=0; while kill -0 "$1" 2>/dev/null; do i=$((i+1)); [ $i -lt 3000 ] || exit 1; sleep 0.2; done; exec "$0"',
      program,
      '$pid',
    ],
    // What the old AppImage has set is wrong for the new one.
    environment: {...Platform.environment}
      ..removeWhere((name, _) => const {'APPIMAGE', 'APPDIR', 'ARGV0', 'OWD'}.contains(name)),
    includeParentEnvironment: false,
    workingDirectory: '/',
    mode: ProcessStartMode.detached,
  );

  /// Runs the installer once the process [pid] has ended, and then starts [program]. If the installation fails, that is
  /// the old version.
  @visibleForTesting
  static Future<void> startWindowsSetup(String setup, String program, int pid) {
    // The paths are no part of the script, because many characters in them would have a meaning there.
    const setupPath = 'ANTASYNC_UPDATE_SETUP', programPath = 'ANTASYNC_UPDATE_PROGRAM';
    final script =
        'Wait-Process -Id $pid -Timeout 600 -ErrorAction SilentlyContinue; '
        'if (Get-Process -Id $pid -ErrorAction SilentlyContinue) { exit 1 }; '
        'Start-Process -FilePath \$env:$setupPath '
        "-ArgumentList '/SILENT','/SUPPRESSMSGBOXES','/NORESTART' -Wait; "
        'Start-Process -FilePath \$env:$programPath';
    // PowerShell ends at once without a console, which a detached process does not have. `start` gives it one of its own.
    const start = ['/c', 'start', '/min', 'powershell.exe'];
    const options = ['-WindowStyle', 'Hidden', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass'];
    return Process.start(
      'cmd.exe',
      [...start, ...options, '-Command', script],
      environment: {setupPath: setup, programPath: program},
      mode: ProcessStartMode.detached,
    );
  }

  static Future<T> _explain<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on TimeoutException {
      throw UpdateException('GitHub does not answer.');
    } on SocketException {
      throw UpdateException('GitHub cannot be reached.');
    } on TlsException {
      throw UpdateException('There is no secure connection to GitHub.');
    } on HttpException {
      throw UpdateException('The connection was interrupted.');
    } on FileSystemException catch (e) {
      throw UpdateException('No access to ${e.path ?? 'the file'}.');
    } on ProcessException catch (e) {
      throw UpdateException('The program “${e.executable}” cannot be started.');
    } on PlatformException {
      throw UpdateException('The installer of the system cannot be opened.');
    }
  }

  /// Lets the browser download [package].
  Future<void> openInBrowser(ReleasePackage package) => _explain(() => openWithSystem('${package.url}'));
}

class _LastDigest implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
