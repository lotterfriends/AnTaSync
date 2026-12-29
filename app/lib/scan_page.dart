import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:zxing2/qrcode.dart';

import 'camera.dart';

/// Reads the pairing code of another device with the camera, and returns it as text.
class ScanPage extends StatefulWidget {
  const ScanPage({super.key, this.cameras});

  /// Null for those of this device.
  final Cameras? cameras;

  @override
  State<ScanPage> createState() => _ScanPageState();
}

class _ScanPageState extends State<ScanPage> {
  bool _found = false;

  void _onText(String text) {
    if (_found || !mounted) return;
    try {
      PairingCode.decode(text);
    } on FormatException {
      return;
    }
    _found = true;
    Navigator.pop(context, text);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Scan QR code')),
    body: widget.cameras != null || Cameras.isSupported
        ? WebcamScanner(cameras: widget.cameras ?? const Cameras(), onText: _onText)
        : MobileScanner(
            onDetect: (capture) => capture.barcodes.map((b) => b.rawValue).nonNulls.forEach(_onText),
            errorBuilder: (context, error) => const _Problem('The camera is not available.'),
          ),
  );
}

class _Problem extends StatelessWidget {
  const _Problem(this.text, {this.onRetry});

  final String text;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text('$text You can also paste the code as text.', textAlign: TextAlign.center),
          if (onRetry != null) ...[
            const SizedBox(height: 16),
            OutlinedButton(onPressed: onRetry, child: const Text('Try again')),
          ],
        ],
      ),
    ),
  );
}

/// Shows the picture of a webcam and reports the QR codes in it.
class WebcamScanner extends StatefulWidget {
  const WebcamScanner({super.key, required this.cameras, required this.onText});

  final Cameras cameras;
  final void Function(String text) onText;

  @override
  State<WebcamScanner> createState() => _WebcamScannerState();
}

class _WebcamScannerState extends State<WebcamScanner> {
  late final AppLifecycleListener _lifecycle;
  List<CameraDevice> _devices = const [];
  String? _device;
  StreamSubscription<CameraFrame>? _frames;
  ui.Image? _picture;
  String? _problem;
  bool _decoding = false;

  /// Counts the starts and stops, so that one that was overtaken notices.
  int _turn = 0;

  @override
  void initState() {
    super.initState();
    // Closing the window only hides it, and the camera must not stay on then.
    _lifecycle = AppLifecycleListener(onHide: _stop, onShow: _start);
    _start();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _turn++;
    unawaited(_frames?.cancel());
    _picture?.dispose();
    super.dispose();
  }

  Future<void> _stop() async {
    _turn++;
    final frames = _frames;
    _frames = null;
    setState(() {
      _picture?.dispose();
      _picture = null;
      _problem = null;
    });
    await frames?.cancel();
  }

  Future<void> _start() async {
    // The camera has to be off before it can be turned on again.
    final stopped = _stop();
    final turn = _turn;
    await stopped;
    try {
      final devices = await widget.cameras.list();
      if (turn != _turn) return;
      if (devices.isEmpty) throw const CameraException('No camera was found.');
      final device = devices.map((d) => d.id).contains(_device) ? _device! : devices.first.id;
      setState(() {
        _devices = devices;
        _device = device;
      });
      late final StreamSubscription<CameraFrame> frames;
      frames = widget.cameras
          .open(device)
          .listen(
            (frame) => frames.pause(_show(frame, turn)),
            onError: (Object e) => _fail(turn, e),
            onDone: () => _fail(turn, const CameraException('The camera was disconnected.')),
          );
      _frames = frames;
    } on CameraException catch (e) {
      _fail(turn, e);
    } on Object {
      _fail(turn, const CameraException('The camera is not available.'));
    }
  }

  void _fail(int turn, Object error) {
    // The first problem is the cause of the others.
    if (turn != _turn || _problem != null) return;
    setState(() {
      _problem = '$error';
      _picture?.dispose();
      _picture = null;
    });
  }

  Future<void> _show(CameraFrame frame, int turn) async {
    final ui.Image picture;
    try {
      picture = await _decodePicture(frame);
    } on Exception {
      // Webcams send a broken picture now and then.
      return;
    }
    if (turn != _turn || _problem != null) return picture.dispose();
    setState(() {
      _picture?.dispose();
      _picture = picture;
    });
    if (!_decoding) unawaited(_search(frame, picture.clone(), turn));
  }

  Future<void> _search(CameraFrame frame, ui.Image picture, int turn) async {
    _decoding = true;
    try {
      final (width, height) = (picture.width, picture.height);
      final pixels = frame.isJpeg ? (await picture.toByteData())!.buffer.asUint8List() : frame.bytes;
      final text = await _findInBackground(pixels, width, height);
      if (text != null && turn == _turn) widget.onText(text);
    } finally {
      picture.dispose();
      _decoding = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final picture = _picture;
    final problem = _problem;
    return Column(
      children: [
        if (_devices.length > 1)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: DropdownButton(
              value: _device,
              isExpanded: true,
              items: [
                for (final device in _devices)
                  DropdownMenuItem(
                    value: device.id,
                    child: Text(device.name, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (id) {
                if (id == _device) return;
                _device = id;
                _start();
              },
            ),
          ),
        Expanded(
          child: problem != null
              ? _Problem(problem, onRetry: _start)
              : picture == null
              ? const Center(child: CircularProgressIndicator())
              : Padding(
                  padding: const EdgeInsets.all(16),
                  // Like a mirror, which makes it easier to aim.
                  child: Transform.flip(
                    flipX: true,
                    child: RawImage(image: picture, fit: BoxFit.contain, width: double.infinity),
                  ),
                ),
        ),
        if (problem == null)
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 24),
            child: Text(
              'Hold the QR code of the other device in front of the camera, so that it is sharp and fills much of the picture.',
              textAlign: TextAlign.center,
            ),
          ),
      ],
    );
  }
}

Future<ui.Image> _decodePicture(CameraFrame frame) async {
  if (frame.isJpeg) {
    final codec = await ui.instantiateImageCodec(frame.bytes);
    try {
      return (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
  }
  final result = Completer<ui.Image>();
  ui.decodeImageFromPixels(frame.bytes, frame.width, frame.height, ui.PixelFormat.rgba8888, result.complete);
  return result.future;
}

// A function of its own, so that the isolate gets nothing but these.
Future<String?> _findInBackground(Uint8List pixels, int width, int height) =>
    Isolate.run(() => findQrCode(pixels, width, height));

/// The text of a QR code in a picture with four bytes for each pixel, or null if there is none.
String? findQrCode(Uint8List pixels, int width, int height) {
  final source = RGBLuminanceSource(width, height, pixels.buffer.asInt32List(pixels.offsetInBytes, width * height));
  // The first copes better with uneven light, the second with blur.
  for (final binarizer in [HybridBinarizer(source), GlobalHistogramBinarizer(source)]) {
    try {
      return QRCodeReader().decode(BinaryBitmap(binarizer), hints: DecodeHints()..put(DecodeHintType.tryHarder)).text;
    } on Object {
      // Besides its own exceptions, the library throws errors when something only looks like a code.
    }
  }
  return null;
}
