import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'camera.dart';

// Video4Linux, the interface of the kernel to cameras. Numbers and offsets are those of linux/videodev2.h on 64 bit.
const _queryCapabilities = 0x80685600;
const _enumerateFormats = 0xc0405602;
const _setFormat = 0xc0d05605;
const _requestBuffers = 0xc0145608;
const _queryBuffer = 0xc0585609;
const _queueBuffer = 0xc058560f;
const _dequeueBuffer = 0xc0585611;
const _streamOn = 0x40045612;
const _streamOff = 0x40045613;

const _videoCapture = 1;
const _memoryMapped = 1;
const _brokenFrame = 0x40;

// The formats that are understood here, the best one first. Uncompressed pictures are easier to read.
const _yuyv = 0x56595559;
const _nv12 = 0x3231564e;
const _mjpeg = 0x47504a4d;
const _formats = [_yuyv, _nv12, _mjpeg];

final _open = DynamicLibrary.process()
    .lookupFunction<Int Function(Pointer<Utf8>, Int), int Function(Pointer<Utf8>, int)>('open');
final _close = DynamicLibrary.process().lookupFunction<Int Function(Int), int Function(int)>('close');
final _ioctl = DynamicLibrary.process()
    .lookupFunction<
      Int Function(Int, UnsignedLong, VarArgs<(Pointer<Uint8>,)>),
      int Function(int, int, Pointer<Uint8>)
    >('ioctl');
final _poll = DynamicLibrary.process()
    .lookupFunction<Int Function(Pointer<Uint8>, UnsignedLong, Int), int Function(Pointer<Uint8>, int, int)>('poll');
final _mmap = DynamicLibrary.process()
    .lookupFunction<
      Pointer<Uint8> Function(Pointer<Void>, Size, Int, Int, Int, Long),
      Pointer<Uint8> Function(Pointer<Void>, int, int, int, int, int)
    >('mmap');
final _munmap = DynamicLibrary.process()
    .lookupFunction<Int Function(Pointer<Uint8>, Size), int Function(Pointer<Uint8>, int)>('munmap');

/// A structure for ioctl.
class _Struct {
  _Struct(int size) : pointer = calloc<Uint8>(size), _size = size;

  final Pointer<Uint8> pointer;
  final int _size;

  late final data = ByteData.sublistView(pointer.asTypedList(_size));

  int operator [](int offset) => data.getUint32(offset, Endian.host);

  void operator []=(int offset, int value) => data.setUint32(offset, value, Endian.host);

  bool call(int file, int request) => _ioctl(file, request, pointer) == 0;

  void free() => calloc.free(pointer);
}

T _withStruct<T>(int size, T Function(_Struct struct) use) {
  final struct = _Struct(size);
  try {
    return use(struct);
  } finally {
    struct.free();
  }
}

int _openDevice(String path) => using((arena) {
  const readWrite = 2, nonBlocking = 0x800, closeOnExec = 0x80000;
  return _open(path.toNativeUtf8(allocator: arena), readWrite | nonBlocking | closeOnExec);
});

/// The best format that the device can record in, or null if it is no camera for us, but for example an infrared one.
int? _formatOf(int file) {
  final canCapture = _withStruct(104, (s) => s.call(file, _queryCapabilities) && s[88] & _videoCapture != 0);
  if (!canCapture) return null;
  final offered = <int>{};
  _withStruct(64, (s) {
    s[4] = _videoCapture;
    while (s.call(file, _enumerateFormats)) {
      offered.add(s[44]);
      s[0]++;
    }
  });
  return _formats.where(offered.contains).firstOrNull;
}

String? _nameOf(File file) {
  try {
    // The kernel cuts long names, which can be in the middle of a character.
    return utf8.decode(file.readAsBytesSync(), allowMalformed: true).trim();
  } on FileSystemException {
    return null;
  }
}

List<CameraDevice> listLinuxCameras() {
  final folder = Directory('/sys/class/video4linux');
  if (!folder.existsSync()) return const [];
  final numbers = [
    for (final entry in folder.listSync())
      if (RegExp(r'/video(\d+)$').firstMatch(entry.path) case final match?) int.parse(match[1]!),
  ]..sort();
  final cameras = <CameraDevice>[];
  var refused = false;
  for (final number in numbers) {
    final id = '/dev/video$number';
    final file = _openDevice(id);
    if (file < 0) {
      refused = true;
      continue;
    }
    try {
      if (_formatOf(file) != null) {
        cameras.add((id: id, name: _nameOf(File('${folder.path}/video$number/name')) ?? id));
      }
    } finally {
      _close(file);
    }
  }
  if (cameras.isEmpty && refused) {
    throw const CameraException('AnTaSync is not allowed to use the camera. On most systems, the group “video” is.');
  }
  return cameras;
}

class LinuxCamera implements CameraReader {
  LinuxCamera._(this._file);

  factory LinuxCamera.open(String id) {
    final file = _openDevice(id);
    if (file < 0) throw CameraException.inUse;
    final camera = LinuxCamera._(file);
    try {
      camera._start();
    } on Object {
      camera.close();
      rethrow;
    }
    return camera;
  }

  final int _file;
  final _buffer = _Struct(88);
  final _buffers = <Uint8List>[];
  final _mapped = <(Pointer<Uint8>, int)>[];
  late final int _format;
  late final int _width;
  late final int _height;
  late final int _stride;
  int _failures = 0;

  void _start() {
    void check(bool success) {
      if (!success) throw CameraException.inUse;
    }

    final format = _formatOf(_file);
    if (format == null) throw CameraException.inUse;
    _withStruct(208, (s) {
      s[0] = _videoCapture;
      s[8] = 1280;
      s[12] = 720;
      s[16] = format;
      // The camera takes the closest size it has.
      check(s.call(_file, _setFormat));
      _width = s[8];
      _height = s[12];
      _format = s[16];
      _stride = s[24];
      check(_formats.contains(_format));
    });
    final count = _withStruct(20, (s) {
      s[0] = 4;
      s[4] = _videoCapture;
      s[8] = _memoryMapped;
      check(s.call(_file, _requestBuffers) && s[0] > 0);
      return s[0];
    });
    _buffer[4] = _videoCapture;
    _buffer[60] = _memoryMapped;
    for (var i = 0; i < count; i++) {
      _buffer[0] = i;
      check(_buffer.call(_file, _queryBuffer));
      final length = _buffer[72];
      const read = 1, write = 2, shared = 1;
      final memory = _mmap(nullptr, length, read | write, shared, _file, _buffer[64]);
      check(memory.address != -1);
      _mapped.add((memory, length));
      _buffers.add(memory.asTypedList(length));
      check(_buffer.call(_file, _queueBuffer));
    }
    check(_stream(_streamOn));
  }

  bool _stream(int request) => _withStruct(4, (s) {
    s[0] = _videoCapture;
    return s.call(_file, request);
  });

  @override
  CameraFrame? read() {
    final events = _withStruct(8, (s) {
      const readable = 1;
      s[0] = _file;
      s.data.setInt16(4, readable, Endian.host);
      return _poll(s.pointer, 1, 200) > 0 ? s.data.getInt16(6, Endian.host) : 0;
    });
    if (events == 0) return null;
    const problem = 0x8 | 0x10 | 0x20;
    // A signal can interrupt the call, but not again and again.
    if (events & problem != 0 || !_buffer.call(_file, _dequeueBuffer)) {
      if (++_failures > 20) throw const CameraException('The camera was disconnected.');
      sleep(const Duration(milliseconds: 10));
      return null;
    }
    _failures = 0;
    try {
      final used = _buffer[8];
      final broken = _buffer[12] & _brokenFrame != 0;
      final bytes = Uint8List.sublistView(_buffers[_buffer[0]], 0, used);
      final needed = switch (_format) {
        _yuyv => _stride * _height,
        _nv12 => _stride * _height * 3 ~/ 2,
        _ => 1,
      };
      if (broken || used < needed) return null;
      return switch (_format) {
        _yuyv => CameraFrame(yuyvToRgba(bytes, _width, _height, _stride), _width, _height),
        _nv12 => CameraFrame(nv12ToRgba(bytes, _width, _height, _stride), _width, _height),
        _ => CameraFrame.jpeg(Uint8List.fromList(bytes), _width, _height),
      };
    } finally {
      _buffer.call(_file, _queueBuffer);
    }
  }

  @override
  void close() {
    _stream(_streamOff);
    for (final (memory, length) in _mapped) {
      _munmap(memory, length);
    }
    _buffer.free();
    _close(_file);
  }
}

@pragma('vm:prefer-inline')
int _clamp(int value) => value < 0 ? 0 : (value > 255 ? 255 : value);

/// One pixel of BT.601, as red, green, blue and alpha in this order in memory.
@pragma('vm:prefer-inline')
int _pixel(int y, int u, int v) {
  final light = 298 * (y - 16) + 128;
  final red = _clamp((light + 409 * (v - 128)) >> 8);
  final green = _clamp((light - 100 * (u - 128) - 208 * (v - 128)) >> 8);
  final blue = _clamp((light + 516 * (u - 128)) >> 8);
  return 0xff000000 | blue << 16 | green << 8 | red;
}

/// [stride] is the length of a row in bytes, which can be more than its pixels take up.
Uint8List yuyvToRgba(Uint8List bytes, int width, int height, int stride) {
  final result = Uint32List(width * height);
  var target = 0;
  for (var row = 0; row < height; row++) {
    var source = row * stride;
    for (var column = 0; column + 1 < width; column += 2, source += 4) {
      final u = bytes[source + 1], v = bytes[source + 3];
      result[target++] = _pixel(bytes[source], u, v);
      result[target++] = _pixel(bytes[source + 2], u, v);
    }
    target = (row + 1) * width;
  }
  return result.buffer.asUint8List();
}

Uint8List nv12ToRgba(Uint8List bytes, int width, int height, int stride) {
  final result = Uint32List(width * height);
  var target = 0;
  for (var row = 0; row < height; row++) {
    final light = row * stride;
    final color = (height + row ~/ 2) * stride;
    for (var column = 0; column < width; column++) {
      final pair = color + (column & ~1);
      result[target++] = _pixel(bytes[light + column], bytes[pair], bytes[pair + 1]);
    }
  }
  return result.buffer.asUint8List();
}
