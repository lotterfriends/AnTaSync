import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'camera_linux.dart';
import 'camera_windows.dart';

/// Why there is no picture, in words for the user.
class CameraException implements Exception {
  const CameraException(this.message);

  static const inUse = CameraException('The camera does not start. Maybe another program is using it.');

  final String message;

  @override
  String toString() => message;
}

typedef CameraDevice = ({String id, String name});

class CameraFrame {
  /// [bytes] are red, green, blue and alpha of each pixel.
  const CameraFrame(this.bytes, this.width, this.height) : isJpeg = false;

  const CameraFrame.jpeg(this.bytes, this.width, this.height) : isJpeg = true;

  final Uint8List bytes;
  final int width;
  final int height;
  final bool isJpeg;
}

/// A camera that is on. All calls block, and have to come from the same thread.
abstract interface class CameraReader {
  /// The next picture, or null if none arrives within a fraction of a second.
  CameraFrame? read();

  void close();
}

/// The webcams of a PC with Linux or Windows. Elsewhere, mobile_scanner brings its own access to the camera.
class Cameras {
  const Cameras();

  static final isSupported = Platform.isLinux || Platform.isWindows;

  Future<List<CameraDevice>> list() => Isolate.run(Platform.isWindows ? listWindowsCameras : listLinuxCameras);

  /// Turns the camera on until the subscription is canceled. While it is paused, pictures are dropped.
  Stream<CameraFrame> open(String id) =>
      readInBackground(Platform.isWindows ? WindowsCamera.open : LinuxCamera.open, id);
}

// What the two sides share: whether to stop, and whether the next picture is wanted.
const _stop = 0;
const _wanted = 1;

/// Completes when the camera that was turned on last is off.
Future<void> _lastEnded = Future.value();

/// Reads what [open] returns in an isolate of its own. Waits until the camera before is off, because it can be the same.
Stream<CameraFrame> readInBackground(CameraReader Function(String id) open, String id) {
  late final StreamController<CameraFrame> frames;
  final flags = calloc<Int32>(2);
  final ended = Completer<void>();
  final port = ReceivePort();

  void end() {
    port.close();
    calloc.free(flags);
    ended.complete();
    unawaited(frames.close());
  }

  void resume() {
    if (!ended.isCompleted) flags[_wanted] = 1;
  }

  // Synchronous, so that the listener can pause before the next picture is asked for.
  frames = StreamController(
    sync: true,
    onListen: () async {
      final lastEnded = _lastEnded;
      _lastEnded = ended.future;
      port.listen((message) {
        switch (message) {
          case CameraFrame():
            frames.add(message);
            if (!frames.isPaused) resume();
          case CameraException():
            frames.addError(message);
          case null:
            end();
        }
      });
      resume();
      await lastEnded;
      if (flags[_stop] != 0) return end();
      try {
        await Isolate.spawn(_read, (open, id, port.sendPort, flags.address), onExit: port.sendPort);
      } on IsolateSpawnException {
        frames.addError(CameraException.inUse);
        end();
      }
    },
    onResume: resume,
    onCancel: () {
      if (!ended.isCompleted) flags[_stop] = 1;
      return ended.future;
    },
  );
  return frames.stream;
}

void _read((CameraReader Function(String id), String, SendPort, int) arguments) {
  final (open, id, port, address) = arguments;
  final flags = Pointer<Int32>.fromAddress(address);
  try {
    final camera = open(id);
    try {
      final silence = Stopwatch()..start();
      while (flags[_stop] == 0) {
        final frame = camera.read();
        if (frame == null) {
          if (silence.elapsed > const Duration(seconds: 10)) throw CameraException.inUse;
          continue;
        }
        silence.reset();
        if (flags[_wanted] == 0) continue;
        flags[_wanted] = 0;
        port.send(frame);
      }
    } finally {
      camera.close();
    }
  } on CameraException catch (e) {
    port.send(e);
  }
}
