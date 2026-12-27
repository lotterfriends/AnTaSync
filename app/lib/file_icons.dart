import 'dart:io';
import 'dart:math';
import 'dart:ui' show TargetImageSize;

import 'package:antasync_core/antasync_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

const _pictures = {'png', 'jpg', 'jpeg', 'gif', 'webp', 'bmp'};

const _maxPictureSize = 30000000;

/// Four bytes of memory for each. Only JPEG can be decoded at a smaller size right away.
const _maxPixels = 25000000;
const _maxPixelsJpeg = 200000000;

final _kinds = <String, (IconData, Color)>{
  for (final type in {..._pictures, 'svg', 'heic', 'avif', 'tif', 'tiff'}) type: (Icons.image, const Color(0xFF8E5BD0)),
  for (final type in ['mp4', 'mkv', 'mov', 'webm', 'avi']) type: (Icons.movie, const Color(0xFFC2477F)),
  for (final type in ['mp3', 'flac', 'ogg', 'opus', 'm4a', 'wav']) type: (Icons.music_note, const Color(0xFFD0662B)),
  for (final type in ['zip', 'gz', 'xz', '7z', 'rar', 'tar']) type: (Icons.inventory_2, const Color(0xFF8A6D3B)),
  for (final type in ['doc', 'docx', 'odt', 'rtf']) type: (Icons.article, const Color(0xFF2F6FC4)),
  for (final type in ['xls', 'xlsx', 'ods', 'csv', 'tsv']) type: (Icons.table_chart, const Color(0xFF2E8B57)),
  for (final type in ['ppt', 'pptx', 'odp']) type: (Icons.co_present, const Color(0xFFD0662B)),
  for (final type in ['txt', 'text', 'log']) type: (Icons.notes, const Color(0xFF5B6B73)),
  for (final type in ['md', 'markdown']) type: (Icons.edit_note, const Color(0xFF5B6B73)),
  for (final type in ['json', 'xml', 'yaml', 'yml', 'toml', 'ini', 'conf', 'html', 'css', 'js', 'sh'])
    type: (Icons.code, const Color(0xFF5B6B73)),
  'pdf': (Icons.picture_as_pdf, const Color(0xFFC8443C)),
  'kdbx': (Icons.key, const Color(0xFF00696E)),
};

/// A folder, a small version of a picture, or a sheet with a sign for the kind of file.
class EntryIcon extends StatelessWidget {
  const EntryIcon({super.key, required this.entry, required this.file, required this.size});

  final FolderEntry entry;

  /// Where it is on this device.
  final String file;
  final double size;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    if (entry.isFolder) {
      return CustomPaint(
        size: Size.square(size),
        painter: _FolderPainter(colors.primary),
        child: SizedBox.square(
          dimension: size,
          child: entry.shared
              ? Padding(
                  padding: EdgeInsets.only(top: size * 0.2),
                  child: Icon(Icons.group, size: size * 0.42, color: colors.onPrimary),
                )
              : null,
        ),
      );
    }
    final type = p.posix.extension(entry.path).toLowerCase().replaceFirst('.', '');
    final (icon, color) = _kinds[type] ?? (Icons.insert_drive_file, const Color(0xFF5B6B73));
    final sheet = CustomPaint(
      size: Size.square(size),
      painter: const _SheetPainter(),
      child: SizedBox.square(
        dimension: size,
        child: Padding(
          padding: EdgeInsets.only(top: size * 0.1),
          child: Icon(icon, size: size * 0.42, color: color),
        ),
      ),
    );
    if (!_pictures.contains(type) || entry.state == EntryState.remoteOnly || entry.size > _maxPictureSize) return sheet;
    final pixels = (size * MediaQuery.devicePixelRatioOf(context)).round();
    return ClipRRect(
      borderRadius: BorderRadius.circular(size * 0.12),
      child: Image(
        image: _Thumbnail(File(file), entry.modified, pixels),
        width: size,
        height: size,
        fit: BoxFit.cover,
        excludeFromSemantics: true,
        frameBuilder: (_, picture, frame, _) => frame == null ? sheet : picture,
        errorBuilder: (_, _, _) => sheet,
      ),
    );
  }
}

/// Flutter remembers pictures by their path. This one is loaded again after a change.
class _Thumbnail extends FileImage {
  const _Thumbnail(super.file, this.modified, this.pixels);

  final DateTime? modified;

  /// For the shorter side.
  final int pixels;

  @override
  ImageStreamCompleter loadImage(FileImage key, ImageDecoderCallback decode) =>
      super.loadImage(key, (buffer, {getTargetSize}) => decode(buffer, getTargetSize: _targetSize));

  /// Is asked before the picture is decoded. A small file can hold a picture that does not fit into the memory.
  TargetImageSize _targetSize(int width, int height) {
    final isJpeg = const {'.jpg', '.jpeg'}.contains(p.extension(file.path).toLowerCase());
    if (width * height > (isJpeg ? _maxPixelsJpeg : _maxPixels)) throw const FormatException('Too many pixels');
    if (min(width, height) <= pixels) return TargetImageSize(width: width, height: height);
    return width < height ? TargetImageSize(width: pixels) : TargetImageSize(height: pixels);
  }

  @override
  bool operator ==(Object other) =>
      super == other && other is _Thumbnail && other.modified == modified && other.pixels == pixels;

  @override
  int get hashCode => Object.hash(super.hashCode, modified, pixels);
}

class _FolderPainter extends CustomPainter {
  const _FolderPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final unit = size.width / 48;
    RRect box(double left, double top, double right, double bottom, double radius) =>
        RRect.fromLTRBR(left * unit, top * unit, right * unit, bottom * unit, Radius.circular(radius * unit));
    final back = Paint()..color = Color.lerp(color, Colors.black, 0.25)!;
    canvas
      ..drawRRect(box(3, 7, 23, 24, 4), back)
      ..drawRRect(box(3, 12, 45, 38, 4), back)
      ..drawRRect(box(3, 17, 45, 42, 4), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_FolderPainter old) => old.color != color;
}

/// White in the dark, too, like paper.
class _SheetPainter extends CustomPainter {
  const _SheetPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final unit = size.width / 48;
    Offset at(double x, double y) => Offset(x * unit, y * unit);
    final radius = Radius.circular(4 * unit);
    final sheet = Path()
      ..moveTo(12 * unit, 3 * unit)
      ..lineTo(29 * unit, 3 * unit)
      ..lineTo(41 * unit, 15 * unit)
      ..lineTo(41 * unit, 41 * unit)
      ..arcToPoint(at(37, 45), radius: radius)
      ..lineTo(11 * unit, 45 * unit)
      ..arcToPoint(at(7, 41), radius: radius)
      ..lineTo(7 * unit, 8 * unit)
      ..arcToPoint(at(12, 3), radius: Radius.circular(5 * unit))
      ..close();
    final fold = Path()
      ..moveTo(29 * unit, 3 * unit)
      ..lineTo(41 * unit, 15 * unit)
      ..lineTo(32 * unit, 15 * unit)
      ..arcToPoint(at(29, 12), radius: Radius.circular(3 * unit))
      ..close();
    canvas
      ..drawPath(sheet, Paint()..color = const Color(0xFFF6F8F8))
      ..drawPath(
        sheet,
        Paint()
          ..color = const Color(0xFFC3CCCE)
          ..style = PaintingStyle.stroke
          ..strokeWidth = unit,
      )
      ..drawPath(fold, Paint()..color = const Color(0xFFC3CCCE));
  }

  @override
  bool shouldRepaint(_SheetPainter old) => false;
}
