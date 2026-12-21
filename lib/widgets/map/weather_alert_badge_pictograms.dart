import 'dart:math' as math;
import 'dart:ui';

import '../../models/weather_alert_badge_catalog.dart';

// Shape-only variants with their own symbol. All coordinates are in a
// 16-logical-pixel drawing space; the host still owns the badge layout.
/// Paints a distinct hazard pictogram when the badge has one. Other products
/// deliberately retain their existing shapes and generic unknown symbol.
bool paintWeatherAlertSpecialPictogram(
  Canvas canvas,
  Rect bounds,
  WeatherAlertBadgeKind glyph,
  Color ink,
  Color field,
  double scale,
) {
  if (glyph == WeatherAlertBadgeKind.rain ||
      glyph == WeatherAlertBadgeKind.snow ||
      glyph == WeatherAlertBadgeKind.lightning ||
      glyph == WeatherAlertBadgeKind.fog) {
    return false;
  }
  final fill = Paint()..color = ink;
  final stroke = Paint()
    ..color = ink
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.45
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  final inset = Paint()..color = field;

  canvas.save();
  canvas.translate(bounds.center.dx, bounds.center.dy);
  canvas.scale(scale);
  switch (glyph) {
    case WeatherAlertBadgeKind.typhoon:
      // Two curling arms turn around a cut-out eye.
      final spiral = Path()
        ..moveTo(-7.3, -1.8)
        ..cubicTo(-4.3, -7.5, 3.5, -8.3, 6.3, -4.3)
        ..cubicTo(3.8, -6.1, 0.8, -4.8, -0.4, -3.2)
        ..cubicTo(3.4, -4.0, 5.9, -1.2, 5.3, 1.6)
        ..cubicTo(4.7, 5.8, -0.3, 8.0, -4.8, 5.9)
        ..quadraticBezierTo(-6.6, 5.1, -7.3, 2.8)
        ..cubicTo(-4.5, 5.2, -1.2, 4.2, 0.2, 2.7)
        ..cubicTo(-2.6, 3.5, -5.7, 1.8, -5.4, -0.8)
        ..quadraticBezierTo(-5.3, -1.9, -4.2, -3.0)
        ..quadraticBezierTo(-5.7, -2.7, -7.3, -1.8)
        ..close();
      canvas.drawPath(spiral, fill);
      canvas.drawCircle(const Offset(0.0, -0.1), 1.55, inset);
      break;
    case WeatherAlertBadgeKind.cold:
    case WeatherAlertBadgeKind.heat:
      final hot = glyph == WeatherAlertBadgeKind.heat;
      double y(double point) => hot ? -point : point;
      final arrow = Path()
        ..moveTo(-3.9, y(-6.7))
        ..lineTo(3.9, y(-6.7))
        ..lineTo(3.9, y(0.4))
        ..lineTo(7.0, y(0.4))
        ..lineTo(0.0, y(7.0))
        ..lineTo(-7.0, y(0.4))
        ..lineTo(-3.9, y(0.4))
        ..close();
      canvas.drawPath(arrow, fill);
      // Degree mark and C are drawn as part of the arrow symbol, without
      // changing the badge's independent text layout.
      final mark = Paint()
        ..color = field
        ..strokeWidth = .78
        ..strokeCap = StrokeCap.round
        ..style = PaintingStyle.stroke;
      final markY = hot ? 3.3 : -3.1;
      canvas.drawCircle(Offset(-2.0, markY - 1.15), .67, mark);
      canvas.drawArc(
        Rect.fromCenter(center: Offset(.9, markY), width: 3.15, height: 3.85),
        .25 * math.pi,
        1.5 * math.pi,
        false,
        mark,
      );
      break;
    case WeatherAlertBadgeKind.gale:
      _windFlag(canvas, stroke);
      break;
    case WeatherAlertBadgeKind.sandstorm:
      final s = Path()
        ..moveTo(2.6, -5.0)
        ..cubicTo(-2.1, -8.0, -6.7, -4.3, -4.9, -1.8)
        ..cubicTo(-4.0, -.3, 1.0, -.2, 2.2, 1.1)
        ..cubicTo(5.0, 4.4, -.7, 8.1, -5.4, 5.3);
      canvas.drawPath(s, stroke);
      canvas.drawLine(const Offset(-5.8, 0), const Offset(6.6, 0), stroke);
      canvas.drawPath(
        Path()
          ..moveTo(4.0, -2.35)
          ..lineTo(6.6, 0)
          ..lineTo(4.0, 2.35),
        stroke,
      );
      break;
    case WeatherAlertBadgeKind.drought:
      for (final x in [-4.5, 0.0, 4.5]) {
        canvas.drawPath(
          Path()
            ..moveTo(x - 1, -6)
            ..lineTo(x + 1.1, -2.8)
            ..lineTo(x - 1, .35)
            ..lineTo(x + .85, 3.65),
          stroke,
        );
      }
      canvas.drawLine(const Offset(-6.8, 6.0), const Offset(6.8, 6.0), stroke);
      break;
    case WeatherAlertBadgeKind.hail:
      // Lantern-like ice crystal facets, kept open enough for a small badge.
      final diamond = Path()
        ..moveTo(0, -7)
        ..lineTo(5.55, -2.9)
        ..lineTo(0, 7)
        ..lineTo(-5.55, -2.9)
        ..close();
      canvas.drawPath(diamond, stroke);
      canvas.drawLine(const Offset(-5.55, -2.9), const Offset(0, .1), stroke);
      canvas.drawLine(const Offset(0, .1), const Offset(5.55, -2.9), stroke);
      canvas.drawLine(const Offset(0, -7), const Offset(0, 7), stroke);
      canvas.drawPath(
        Path()
          ..moveTo(0, -7)
          ..lineTo(5.55, -2.9)
          ..lineTo(0, .1)
          ..close(),
        fill,
      );
      break;
    case WeatherAlertBadgeKind.frost:
      canvas.drawPath(
        Path()
          ..moveTo(-6.9, -4.9)
          ..lineTo(-6.9, 5.1)
          ..quadraticBezierTo(-6.9, 6.15, -5.65, 6.15)
          ..lineTo(5.65, 6.15)
          ..quadraticBezierTo(6.9, 6.15, 6.9, 5.1)
          ..lineTo(6.9, -4.9),
        stroke,
      );
      for (var i = 0; i < 3; i++) {
        final a = i * math.pi / 3;
        final off = Offset(math.cos(a) * 3.5, math.sin(a) * 3.5);
        canvas.drawLine(
          const Offset(0, -.6) - off,
          const Offset(0, -.6) + off,
          stroke,
        );
      }
      break;
    case WeatherAlertBadgeKind.haze:
      final loop = Path()
        ..moveTo(0, 0)
        ..cubicTo(2.25, -3.25, 5.7, -4.15, 7.0, -1.6)
        ..cubicTo(8.65, 1.55, 5.55, 4.05, 2.7, 2.25)
        ..quadraticBezierTo(1.25, 1.4, 0, 0)
        ..cubicTo(-2.25, -3.25, -5.7, -4.15, -7.0, -1.6)
        ..cubicTo(-8.65, 1.55, -5.55, 4.05, -2.7, 2.25)
        ..quadraticBezierTo(-1.25, 1.4, 0, 0)
        ..close();
      canvas.drawPath(loop, stroke);
      break;
    case WeatherAlertBadgeKind.roadIcing:
      // A sliding car, not the generic snowflake used for snowfall.
      canvas.save();
      canvas.translate(-.05, -2.65);
      canvas.rotate(.26);
      canvas.drawPath(
        Path()
          ..moveTo(-4.6, -.7)
          ..lineTo(-3.4, -3.5)
          ..quadraticBezierTo(-3.0, -4.2, -2.05, -4.2)
          ..lineTo(2.05, -4.2)
          ..quadraticBezierTo(3.0, -4.2, 3.4, -3.5)
          ..lineTo(4.6, -.7)
          ..lineTo(5.2, .45)
          ..lineTo(5.2, 2.95)
          ..quadraticBezierTo(5.2, 3.5, 4.5, 3.5)
          ..lineTo(3.0, 3.5)
          ..lineTo(3.0, 2.7)
          ..lineTo(-3.0, 2.7)
          ..lineTo(-3.0, 3.5)
          ..lineTo(-4.5, 3.5)
          ..quadraticBezierTo(-5.2, 3.5, -5.2, 2.95)
          ..lineTo(-5.2, .45)
          ..close(),
        fill,
      );
      canvas.drawPath(
        Path()
          ..moveTo(-3.4, -.6)
          ..lineTo(-2.3, -3)
          ..lineTo(2.3, -3)
          ..lineTo(3.4, -.6)
          ..close(),
        inset,
      );
      canvas.drawCircle(const Offset(-3.4, 1.08), .65, inset);
      canvas.drawCircle(const Offset(3.4, 1.08), .65, inset);
      canvas.restore();
      for (final x in [-3.55, 2.25]) {
        canvas.drawPath(
          Path()
            ..moveTo(x, 2.75)
            ..lineTo(x - 1.4, 4.8)
            ..lineTo(x + 1.7, 7.0),
          stroke,
        );
      }
      break;
    case WeatherAlertBadgeKind.forestFire:
      final flame = Path()
        ..moveTo(.4, 7.0)
        ..cubicTo(-5.7, 7.2, -7.8, 2.75, -4.2, -1.3)
        ..quadraticBezierTo(-4.8, 1.0, -3.0, 1.45)
        ..cubicTo(-3.3, -1.0, .0, -2.8, -1.0, -6.6)
        ..cubicTo(3.1, -5.1, 1.3, -1.4, 1.5, -.4)
        ..quadraticBezierTo(4.0, -1.6, 3.4, -4.0)
        ..cubicTo(8.25, .3, 7.0, 7.0, .4, 7.0)
        ..close();
      canvas.drawPath(flame, fill);
      canvas.drawPath(
        Path()
          ..moveTo(.1, 5.7)
          ..quadraticBezierTo(-2.9, 4.1, .4, 1.5)
          ..quadraticBezierTo(.1, 3.2, 1.85, 3.55)
          ..quadraticBezierTo(1.5, 5.35, .1, 5.7)
          ..close(),
        inset,
      );
      break;
    case WeatherAlertBadgeKind.thunderGust:
      canvas.save();
      canvas.translate(-3.0, -1.9);
      canvas.scale(.68);
      _windFlag(canvas, stroke);
      canvas.restore();
      canvas.drawPath(
        Path()
          ..moveTo(2.7, -2.65)
          ..lineTo(-.9, 2.8)
          ..lineTo(1.8, 2.8)
          ..lineTo(.1, 7.15)
          ..lineTo(6.1, .7)
          ..lineTo(3.2, .7)
          ..lineTo(5.2, -2.65)
          ..close(),
        fill,
      );
      break;
    case WeatherAlertBadgeKind.rain:
    case WeatherAlertBadgeKind.snow:
    case WeatherAlertBadgeKind.lightning:
    case WeatherAlertBadgeKind.fog:
      break;
  }
  canvas.restore();
  return true;
}

void _windFlag(Canvas canvas, Paint stroke) {
  canvas.drawLine(const Offset(-5.65, 6.7), const Offset(-1.6, -6.25), stroke);
  canvas.drawPath(
    Path()
      ..moveTo(-1.6, -6.25)
      ..lineTo(6.35, -2.55)
      ..lineTo(-2.95, -1.4)
      ..close(),
    stroke,
  );
}
