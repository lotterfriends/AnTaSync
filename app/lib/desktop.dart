import 'dart:async';
import 'dart:io';

import 'package:antasync_core/antasync_core.dart';
import 'package:flutter/services.dart';

import 'controller.dart';
import 'messages.dart';

/// Opens a file or folder with the program the desktop has chosen for it.
Future<void> openWithDesktop(String path) async {
  await Process.start('xdg-open', [path], mode: ProcessStartMode.detached);
}

/// Keeps the tray icon on Linux up to date and carries out its menu. The other side of the channel
/// is linux/runner/tray.cc.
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
          if (vault != null) await openWithDesktop(vault.config.folder);
        case 'sync':
          _controller.syncNow();
        case 'quit':
          await _controller.quit();
      }
    });
    _controller.addListener(_update);
    _update();
  }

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
