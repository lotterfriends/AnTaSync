import 'dart:async';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';

import 'controller.dart';
import 'messages.dart';
import 'windows.dart';

/// Whether this is a PC: with a tray icon, dialogs of the system, and syncing that goes on without a window.
final isDesktop = !Platform.isAndroid;

/// No app on this phone can show such a file.
class NoAppException implements Exception {}

/// Opens a file or web address with the program the system has chosen for it, on a PC also a folder.
Future<void> openWithSystem(String path) async {
  if (Platform.isAndroid) {
    final found = await const MethodChannel('antasync/open').invokeMethod<bool>('open', path);
    if (found != true) throw NoAppException();
    return;
  }
  if (Platform.isWindows) return shellOpen(path);
  await Process.start(Platform.isMacOS ? 'open' : 'xdg-open', [path], mode: ProcessStartMode.detached);
}

/// Lets the user choose files, and hands the path of each to [use].
Future<void> pickFiles(Future<void> Function(String path) use) async {
  if (!Platform.isAndroid) {
    for (final file in await openFiles()) {
      await use(file.path);
    }
    return;
  }
  // file_selector would hold all of them in memory at once.
  final copies = await const MethodChannel('antasync/files').invokeListMethod<String>('pick') ?? const [];
  try {
    for (final path in copies) {
      await use(path);
    }
  } finally {
    for (final path in copies) {
      File(path).parent.deleteSync(recursive: true);
    }
  }
}

/// Keeps the icon in the tray or menu bar up to date and carries out its menu. The other side of the channel is
/// tray.cc for Linux, tray.cpp for Windows and Desktop.swift for macOS.
class TrayIcon {
  TrayIcon(this._controller);

  static const _channel = MethodChannel('antasync/desktop');

  final AppController _controller;
  (String, String)? _shown;

  Future<void> show() async {
    _channel.setMethodCallHandler((call) async {
      switch (call.arguments) {
        case 'folder':
          final vault = _controller.vault;
          if (vault != null) await openWithSystem(vault.config.folder);
        case 'sync':
          _controller.syncNow();
        case 'quit':
          if (_controller.confirmQuit case final confirm?) {
            await _channel.invokeMethod<void>('showWindow');
            if (!await confirm()) return;
          }
          await _controller.quit();
      }
    });
    _controller.addListener(_update);
    _update();
  }

  /// Windows keeps showing the icon of a program that just ends.
  static Future<void> remove() => _channel.invokeMethod('removeTray');

  void _update() {
    final status = _controller.status;
    final next = _controller.vault == null
        ? ('antasync-attention', 'Not set up yet')
        : (_icon(status), statusTitle(status));
    if (next == _shown) return;
    _shown = next;
    unawaited(_channel.invokeMethod<bool>('setTray', {'icon': next.$1, 'text': next.$2}));
  }

  String _icon(SyncStatus status) => switch (status.phase) {
    SyncPhase.starting || SyncPhase.syncing || SyncPhase.busy => 'antasync-syncing',
    SyncPhase.idle => status.issues.isEmpty ? 'antasync-ok' : 'antasync-attention',
    SyncPhase.offline => 'antasync-offline',
    SyncPhase.needsAttention => 'antasync-attention',
  };
}
