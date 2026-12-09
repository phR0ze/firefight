import 'package:flutter/material.dart';

import '../theme.dart';

/// The Firefight flame with its countdown face, as in the launcher and tray icons. Drawn from the
/// same geometry as assets/icon/*.svg (a 100-unit square, cropped to the glyph), so it stays sharp
/// at any size without an SVG dependency. Like [Icon], size and color default to the ambient
/// [IconTheme], so it also works as a navigation destination.
class FirefightLogo extends StatelessWidget {
  const FirefightLogo({super.key, this.size, this.color});

  final double? size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = IconTheme.of(context);
    final side = size ?? theme.size ?? 24;
    return CustomPaint(size: Size.square(side), painter: _LogoPainter(color ?? theme.color ?? Palette.amber));
  }
}

class _LogoPainter extends CustomPainter {
  _LogoPainter(this.color);
  final Color color;

  // The SVG viewBox "12 9 76 76" that crops the glyph.
  static const _origin = Offset(12, 9);
  static const _extent = 76.0;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / _extent, size.height / _extent);
    canvas.translate(-_origin.dx, -_origin.dy);

    const face = Offset(50, 62);
    final flame = Path()
      ..fillType = PathFillType.evenOdd
      ..moveTo(50, 10)
      ..cubicTo(54, 24, 74, 36, 74, 60)
      ..arcToPoint(const Offset(26, 60), radius: const Radius.circular(24))
      ..cubicTo(26, 48, 32, 40, 38, 34)
      ..cubicTo(38, 42, 41, 46, 45, 48)
      ..cubicTo(44, 34, 46, 22, 50, 10)
      ..close()
      ..addOval(Rect.fromCircle(center: face, radius: 15));
    final fill = Paint()..color = color;
    canvas.drawPath(flame, fill);

    // Time left: three quarters of the ring, from 12 o'clock clockwise to 9 o'clock.
    final ring = Path()
      ..moveTo(50, 52)
      ..arcToPoint(const Offset(40, 62), radius: const Radius.circular(10), largeArc: true);
    canvas.drawPath(
      ring,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 4
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawCircle(face, 2.6, fill);
  }

  @override
  bool shouldRepaint(_LogoPainter old) => old.color != color;
}
