import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'windows.dart' as windows;

const _id = 'io.github.lotterfriends.antasync';

/// Starts AnTaSync with the desktop session, without a window. On a PC only.
bool get autostartEnabled => Platform.isWindows ? windows.startsAtLogin : _entry.existsSync();

set autostartEnabled(bool value) {
  // An AppImage runs from a folder that is another one each time.
  final program = Platform.environment['APPIMAGE'] ?? Platform.resolvedExecutable;
  if (Platform.isWindows) {
    windows.setLoginCommand(value ? '"$program" --background' : null);
  } else if (value) {
    _entry
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(Platform.isMacOS ? launchAgent(program) : desktopEntry(program));
  } else if (_entry.existsSync()) {
    _entry.deleteSync();
  }
}

File get _entry {
  final env = Platform.environment;
  if (Platform.isMacOS) return File(p.join(env['HOME']!, 'Library', 'LaunchAgents', '$_id.plist'));
  final config = env['XDG_CONFIG_HOME'] ?? p.join(env['HOME']!, '.config');
  return File(p.join(config, 'autostart', '$_id.desktop'));
}

String desktopEntry(String program) {
  // Quoting rules of the Desktop Entry Specification.
  final quoted = program
      .replaceAllMapped(RegExp(r'[\\"`$]'), (m) => '\\${m[0]}')
      .replaceAll(r'\', r'\\')
      .replaceAll('%', '%%');
  return '[Desktop Entry]\nType=Application\nName=AnTaSync\nExec="$quoted" --background\nX-GNOME-Autostart-enabled=true\n';
}

String launchAgent(String program) =>
    '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$_id</string>
  <key>ProgramArguments</key>
  <array>
    <string>${const HtmlEscape(HtmlEscapeMode.element).convert(program)}</string>
    <string>--background</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>ProcessType</key>
  <string>Interactive</string>
</dict>
</plist>
''';
