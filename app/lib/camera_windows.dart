import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'camera.dart';

// The other side is windows/camera/camera.cpp.
typedef _OpenNative = Pointer<Void> Function(Pointer<Utf16>, Pointer<Int32>);
typedef _OpenDart = Pointer<Void> Function(Pointer<Utf16>, Pointer<Int32>);

/// Editions of Windows without media features cannot load it.
DynamicLibrary _library([String path = 'antasync_camera.dll']) {
  try {
    return DynamicLibrary.open(path);
  } on ArgumentError {
    throw const CameraException('This edition of Windows needs the “Media Feature Pack” to use a camera.');
  }
}

CameraException _describe(int error) {
  const accessDenied = 0x80070005;
  return error.toUnsigned(32) == accessDenied
      ? const CameraException(
          'Windows does not let AnTaSync use the camera. You can allow it in the settings of Windows, under '
          '“Privacy & security”, “Camera”.',
        )
      : CameraException.inUse;
}

List<CameraDevice> listWindowsCameras() => using((arena) {
  const capacity = 32768;
  final text = arena<Uint16>(capacity);
  final list = _library().lookupFunction<Int32 Function(Pointer<Uint16>, Int32), int Function(Pointer<Uint16>, int)>(
    'antasync_camera_list',
  );
  final length = list(text, capacity);
  if (length < 0) throw _describe(length);
  final lines = text.cast<Utf16>().toDartString(length: length).split('\n');
  return [for (var i = 0; i + 1 < lines.length; i += 2) (id: lines[i], name: lines[i + 1])];
});

class WindowsCamera implements CameraReader {
  WindowsCamera._(this._native, this._camera);

  factory WindowsCamera.open(String id) => WindowsCamera._start(_library(), 'antasync_camera_open', id);

  /// Plays the video at [path] instead, for tests on machines without a camera.
  factory WindowsCamera.openVideo(String library, String path) =>
      WindowsCamera._start(_library(library), 'antasync_camera_open_video', path);

  factory WindowsCamera._start(DynamicLibrary library, String function, String argument) => using((arena) {
    final error = arena<Int32>();
    final camera = library.lookupFunction<_OpenNative, _OpenDart>(function)(
      argument.toNativeUtf16(allocator: arena),
      error,
    );
    if (camera == nullptr) throw _describe(error.value);
    return WindowsCamera._(library, camera);
  });

  final DynamicLibrary _native;
  final Pointer<Void> _camera;

  late final _read = _native
      .lookupFunction<
        Int32 Function(Pointer<Void>, Pointer<Pointer<Uint8>>, Pointer<Int32>, Pointer<Int32>),
        int Function(Pointer<Void>, Pointer<Pointer<Uint8>>, Pointer<Int32>, Pointer<Int32>)
      >('antasync_camera_read');

  @override
  CameraFrame? read() => using((arena) {
    final pixels = arena<Pointer<Uint8>>();
    final width = arena<Int32>();
    final height = arena<Int32>();
    final result = _read(_camera, pixels, width, height);
    if (result < 0) throw _describe(result);
    if (result == 0) return null;
    final bytes = Uint8List.fromList(pixels.value.asTypedList(width.value * height.value * 4));
    return CameraFrame(bytes, width.value, height.value);
  });

  @override
  void close() => _native.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
    'antasync_camera_close',
  )(_camera);
}
