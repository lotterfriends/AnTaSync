import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:antasync/camera.dart';
import 'package:antasync/camera_linux.dart';
import 'package:antasync/camera_windows.dart';
import 'package:antasync/scan_page.dart';
import 'package:antasync_core/antasync_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final code = File('test/data/pairing-code.txt').readAsStringSync().trim();

/// A picture of a QR code that is held at an angle, in uneven light, with noise.
CameraFrame photo(String text) {
  const width = 640, height = 480;
  final modules = qrModules(text);
  final random = Random(1);
  final (sine, cosine) = (sin(0.2), cos(0.2));
  final size = 340 / modules.length;
  final pixels = Uint32List(width * height);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      final (dx, dy) = (x - width / 2, y - height / 2);
      final column = ((dx * cosine + dy * sine) / size + modules.length / 2).floor();
      final row = ((dy * cosine - dx * sine) / size + modules.length / 2).floor();
      bool inside(int i) => i >= 0 && i < modules.length;
      final dark = inside(row) && inside(column) && modules[row][column];
      final light = (dark ? 30 : 130) + x * 80 ~/ width + random.nextInt(20);
      pixels[y * width + x] = 0xff000000 | light << 16 | light << 8 | light;
    }
  }
  return CameraFrame(pixels.buffer.asUint8List(), width, height);
}

/// Sends one picture after the other, until [end], or the error [failure] right away.
class TestReader implements CameraReader {
  TestReader(this.end);

  static CameraReader open(String id) => id == 'broken' ? throw CameraException.inUse : TestReader(id);

  /// A file that appears when the camera is off.
  final String end;

  @override
  CameraFrame? read() {
    sleep(const Duration(milliseconds: 5));
    return CameraFrame(Uint8List(4), 1, 1);
  }

  @override
  void close() => File(end).createSync();
}

class TestCameras extends Cameras {
  TestCameras(this.devices, this.frame);

  final List<CameraDevice> devices;
  final CameraFrame frame;
  final log = <String>[];

  @override
  Future<List<CameraDevice>> list() async => devices;

  @override
  Stream<CameraFrame> open(String id) {
    late final StreamController<CameraFrame> controller;
    controller = StreamController(
      onListen: () {
        log.add('on $id');
        if (id == 'broken') {
          controller.addError(CameraException.inUse);
          controller.close();
        } else {
          controller.add(frame);
        }
      },
      onCancel: () => log.add('off $id'),
    );
    return controller.stream;
  }
}

class UnreadableCameras extends Cameras {
  @override
  Future<List<CameraDevice>> list() async => throw const FileSystemException();
}

/// Reads pictures until one of them has a QR code.
Future<String?> scan(Stream<CameraFrame> frames) async {
  await for (final frame in frames.timeout(const Duration(seconds: 20))) {
    if (frame.isJpeg) return 'JPEG';
    if (findQrCode(frame.bytes, frame.width, frame.height) case final text?) return text;
  }
  return null;
}

void main() {
  test('finds a pairing code in a picture', () {
    final frame = photo(code);
    expect(findQrCode(frame.bytes, frame.width, frame.height), code);
    expect(findQrCode(Uint8List(640 * 480 * 4), 640, 480), isNull);
  });

  test('converts the colors of webcams', () {
    // Two pixels, white and black, then red twice. The rows are longer than their pixels.
    final yuyv = Uint8List.fromList([235, 128, 16, 128, 0, 0, 82, 90, 82, 240, 0, 0]);
    expect(yuyvToRgba(yuyv, 2, 2, 6), [255, 255, 255, 255, 0, 0, 0, 255, 255, 1, 0, 255, 255, 1, 0, 255]);
    final nv12 = Uint8List.fromList([82, 82, 0, 82, 82, 0, 90, 240, 0]);
    expect(nv12ToRgba(nv12, 2, 2, 3), [
      for (var i = 0; i < 4; i++) ...[255, 1, 0, 255],
    ]);
  });

  test('reads a camera in the background, and turns it off', () async {
    final folder = Directory.systemTemp.createTempSync();
    addTearDown(() => folder.deleteSync(recursive: true));
    final off = File('${folder.path}/off');
    expect(await readInBackground(TestReader.open, off.path).take(3).length, 3);
    expect(off.existsSync(), isTrue);
    await expectLater(
      readInBackground(TestReader.open, 'broken'),
      emitsInOrder([emitsError(CameraException.inUse), emitsDone]),
    );
  });

  test('waits for a camera to be off before it turns on the next one', () async {
    final folder = Directory.systemTemp.createTempSync();
    addTearDown(() => folder.deleteSync(recursive: true));
    final off = File('${folder.path}/off');
    final first = readInBackground(TestReader.open, off.path).listen(null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    unawaited(first.cancel());
    // Canceled before its turn, so it is never on.
    final skipped = File('${folder.path}/skipped');
    await readInBackground(TestReader.open, skipped.path).listen(null).cancel();
    expect(skipped.existsSync(), isFalse);
    await readInBackground((id) {
      if (!File(id).existsSync()) throw CameraException.inUse;
      return TestReader('$id-again');
    }, off.path).first;
  });

  Future<void> show(WidgetTester tester, Cameras cameras, void Function(String?) onResult) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => onResult(
              await Navigator.push(context, MaterialPageRoute<String>(builder: (_) => ScanPage(cameras: cameras))),
            ),
            child: const Text('Scan'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Scan'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  /// Pictures are decoded outside of the fake time of widget tests.
  Future<void> wait(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(done(), isTrue);
  }

  testWidgets('returns the pairing code that the webcam sees, and turns it off', (tester) async {
    final cameras = TestCameras([(id: 'a', name: 'A')], photo(code));
    String? result;
    await show(tester, cameras, (text) => result = text);
    await wait(tester, () => result != null);
    expect(result, code);
    await tester.pumpAndSettle();
    expect(cameras.log, ['on a', 'off a']);
  });

  testWidgets('reads JPEG without the tables that webcams leave out', (tester) async {
    final frame = CameraFrame.jpeg(File('test/data/webcam.jpg').readAsBytesSync(), 640, 480);
    String? result;
    await show(tester, TestCameras([(id: 'a', name: 'A')], frame), (text) => result = text);
    await wait(tester, () => result != null);
    expect(result, code);
  });

  testWidgets('ignores other QR codes, and is off while the window is hidden', (tester) async {
    final cameras = TestCameras([(id: 'a', name: 'A')], photo('https://example.org'));
    var closed = false;
    await show(tester, cameras, (_) => closed = true);
    await wait(tester, () => find.byType(RawImage).evaluate().isNotEmpty);
    await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    expect(closed, isFalse);

    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
    expect(cameras.log, ['on a', 'off a']);
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await tester.pump();
    await tester.pump();
    expect(cameras.log, ['on a', 'off a', 'on a']);
  });

  testWidgets('offers another camera if one does not work', (tester) async {
    final cameras = TestCameras([(id: 'broken', name: 'Broken'), (id: 'b', name: 'Good')], photo(code));
    String? result;
    await show(tester, cameras, (text) => result = text);
    expect(find.textContaining('Maybe another program is using it. You can also paste'), findsOneWidget);
    await tester.tap(find.text('Broken'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Good').last);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await wait(tester, () => result != null);
    expect(result, code);
  });

  testWidgets('says so if the cameras cannot be listed', (tester) async {
    await show(tester, UnreadableCameras(), (_) {});
    expect(find.textContaining('The camera is not available.'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });

  testWidgets('says that there is no camera', (tester) async {
    await show(tester, TestCameras([], photo('')), (_) {});
    expect(find.text('No camera was found. You can also paste the code as text.'), findsOneWidget);
  });

  // These need a camera or what stands in for it, see tool/test_camera.sh.
  final device = Platform.environment['ANTASYNC_TEST_CAMERA'];
  test('scans with a camera on Linux', () async {
    const cameras = Cameras();
    expect((await cameras.list()).map((c) => c.id), contains(device));
    final expected = Platform.environment['ANTASYNC_TEST_CAMERA_JPEG'] == null ? code : 'JPEG';
    // Twice, because the first time has to give the camera back.
    expect(await scan(cameras.open(device!)), expected);
    expect(await scan(cameras.open(device)), expected);
  }, skip: device == null);

  final library = Platform.environment['ANTASYNC_TEST_CAMERA_LIBRARY'];
  test('scans with Media Foundation on Windows', () async {
    CameraReader play(String path) => WindowsCamera.openVideo(library!, path);
    expect(await scan(readInBackground(play, File('test/data/pairing-code.mp4').absolute.path)), code);
    expect(await const Cameras().list(), isEmpty);
  }, skip: library == null);
}
