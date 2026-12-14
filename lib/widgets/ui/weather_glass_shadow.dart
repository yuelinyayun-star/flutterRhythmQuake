import 'package:flutter/material.dart';

/// CSS outer shadows never paint through the card's translucent fill.
/// Clip the draw to the exterior; this does not sample the backdrop.
class WeatherGlassOuterShadow extends StatelessWidget {
  const WeatherGlassOuterShadow({
    super.key,
    required this.child,
    this.radius = 22,
    this.color = const Color(0x47000000),
    this.blurRadius = 28,
    this.spread = -8,
  });
  final Widget child;
  final double radius, blurRadius, spread;
  final Color color;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: _GlassOuterShadowPainter(radius, color, blurRadius, spread),
    child: child,
  );
}

class _GlassOuterShadowPainter extends CustomPainter {
  const _GlassOuterShadowPainter(
    this.radius,
    this.color,
    this.blurRadius,
    this.spread,
  );
  final double radius, blurRadius, spread;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final rect = Offset.zero & size;
    final border = RRect.fromRectAndRadius(rect, Radius.circular(radius));
    final shadow = BoxShadow(
      color: color,
      blurRadius: blurRadius,
      spreadRadius: spread,
    );
    final shifted = border.inflate(spread).shift(const Offset(0, 10));
    final outside = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(rect.inflate(blurRadius * 2))
      ..addRRect(border);
    canvas.save();
    canvas.clipPath(outside, doAntiAlias: true);
    canvas.drawRRect(shifted, shadow.toPaint());
    canvas.restore();
  }

  @override
  bool shouldRepaint(_GlassOuterShadowPainter oldDelegate) =>
      oldDelegate.radius != radius ||
      oldDelegate.color != color ||
      oldDelegate.blurRadius != blurRadius ||
      oldDelegate.spread != spread;
}
