import 'dart:ffi';

import 'package:ffi/ffi.dart';

// The few functions of Windows that Dart itself does not offer.

typedef _ShellExecute = int Function(int, Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>, int);
typedef _SetValue = int Function(int, Pointer<Utf16>, Pointer<Utf16>, int, Pointer<Utf16>, int);
typedef _GetValue = int Function(
  int,
  Pointer<Utf16>,
  Pointer<Utf16>,
  int,
  Pointer<Void>,
  Pointer<Void>,
  Pointer<Uint32>,
);
typedef _DeleteValue = int Function(int, Pointer<Utf16>, Pointer<Utf16>);

final _advapi32 = DynamicLibrary.open('advapi32.dll');
final _shellExecute = DynamicLibrary.open('shell32.dll')
    .lookupFunction<
      IntPtr Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>, Pointer<Utf16>, Int32),
      _ShellExecute
    >('ShellExecuteW');
final _setValue = _advapi32
    .lookupFunction<Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Utf16>, Uint32), _SetValue>(
      'RegSetKeyValueW',
    );
final _getValue = _advapi32
    .lookupFunction<
      Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>, Uint32, Pointer<Void>, Pointer<Void>, Pointer<Uint32>),
      _GetValue
    >('RegGetValueW');
final _deleteValue = _advapi32.lookupFunction<Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Utf16>), _DeleteValue>(
  'RegDeleteKeyValueW',
);

const _currentUser = 0x80000001;
const _string = 1; // REG_SZ
const _onlyStrings = 2; // RRF_RT_REG_SZ
const _showNormal = 1;

// The installer removes this value together with the app, see packaging/windows/antasync.iss.
const _runKey = r'Software\Microsoft\Windows\CurrentVersion\Run';
const _runName = 'AnTaSync';

/// Opens a file or folder with the program that Windows has chosen for it.
void shellOpen(String path) => using((arena) {
  final verb = 'open'.toNativeUtf16(allocator: arena);
  _shellExecute(0, verb, path.toNativeUtf16(allocator: arena), nullptr, nullptr, _showNormal);
});

/// Whether Windows starts the app when the user logs in.
bool get startsAtLogin => using(
  (arena) =>
      _getValue(
        _currentUser,
        _runKey.toNativeUtf16(allocator: arena),
        _runName.toNativeUtf16(allocator: arena),
        _onlyStrings,
        nullptr,
        nullptr,
        nullptr,
      ) ==
      0,
);

/// Lets Windows run [command] when the user logs in, or nothing if it is null.
void setLoginCommand(String? command) => using((arena) {
  final key = _runKey.toNativeUtf16(allocator: arena), name = _runName.toNativeUtf16(allocator: arena);
  if (command == null) {
    _deleteValue(_currentUser, key, name);
  } else {
    final value = command.toNativeUtf16(allocator: arena);
    _setValue(_currentUser, key, name, _string, value, (command.length + 1) * sizeOf<Uint16>());
  }
});
