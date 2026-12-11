// Frozen pre-cache renderer for pixel regression. Do not use in production.
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutterrhythmquake/models/cmt_moment_tensor.dart';

class ReferenceCmtBall extends StatelessWidget {
  const ReferenceCmtBall({
    super.key,
    required this.diameter,
    required this.tensor,
    required this.plane1,
    required this.plane2,
  });
  final double diameter;
  final CmtMomentTensor tensor;
  final String plane1, plane2;
  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(diameter),
    painter: _P(tensor, plane1, plane2),
  );
}

class _P extends CustomPainter {
  const _P(this.tensor, this.plane1, this.plane2);
  final CmtMomentTensor tensor;
  final String plane1, plane2;
  @override
  void paint(Canvas canvas, Size size) => _paintCmtBeachball(
    canvas,
    size.center(Offset.zero),
    size.shortestSide / 2,
    momentTensor: tensor,
    nodalPlane: plane1,
    nodalPlane2: plane2,
  );
  @override
  bool shouldRepaint(_P oldDelegate) => true;
}

void _paintCmtBeachball(
  Canvas canvas,
  Offset center,
  double r, {
  required CmtMomentTensor? momentTensor,
  required String? nodalPlane,
  required String? nodalPlane2,
}) {
  final mechanism = momentTensor != null
      ? _FocalMechanism.fromMomentTensor(momentTensor)
      : _FocalMechanism.tryParse(nodalPlane) ??
            _FocalMechanism.tryParse(nodalPlane2);
  if (mechanism == null || r <= 0) return;

  final circlePaint = Paint()
    ..color = Colors.white.withValues(alpha: 0.85)
    ..style = PaintingStyle.fill;
  canvas.drawCircle(center, r, circlePaint);

  final fillDark = Paint()
    ..color = const Color(0xFFE53935)
    ..style = PaintingStyle.fill;

  const int n = 96;
  final cellW = 2.0 * r / n + 1;
  for (int i = 0; i < n; i++) {
    final px = center.dx - r + (2 * r * i) / n;
    for (int j = 0; j < n; j++) {
      final py = center.dy - r + (2 * r * j) / n;
      final dx = (px - center.dx) / r;
      final dy = (py - center.dy) / r;
      final r2 = dx * dx + dy * dy;
      if (r2 > 1.0) continue;

      final denom = 1.0 + r2;
      final east = 2.0 * dx / denom;
      final north = -2.0 * dy / denom;
      final down = (1.0 - r2) / denom;
      if (mechanism.amplitude(north, east, down) > 0) {
        canvas.drawRect(
          Rect.fromCenter(center: Offset(px, py), width: cellW, height: cellW),
          fillDark,
        );
      }
    }
  }

  final borderPaint = Paint()
    ..color = Colors.black54
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.2;
  canvas.drawCircle(center, r, borderPaint);

  // The tensor fill remains authoritative. These lines are the two official
  // double-couple nodal planes, overlaid only when the source supplied them.
  _drawDoubleCoupleNodalLines(canvas, center, r, <String?>[
    nodalPlane,
    nodalPlane2,
  ]);
}

void _drawDoubleCoupleNodalLines(
  Canvas canvas,
  Offset center,
  double r,
  List<String?> planes,
) {
  final line = Paint()
    ..color = Colors.black
    ..style = PaintingStyle.stroke
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..strokeWidth = max(1.0, r * 0.055);

  for (final plane in planes) {
    for (final path in _projectNodalPlanePaths(plane, center, r)) {
      canvas.drawPath(path, line);
    }
  }
}

List<ui.Path> _projectNodalPlanePaths(String? plane, Offset center, double r) {
  final parsed = _StrikeDipRake.tryParse(plane);
  if (parsed == null || r <= 0) return const <ui.Path>[];

  final strike = parsed.strike * pi / 180.0;
  final dip = parsed.dip * pi / 180.0;

  // A horizontal strike vector and a perpendicular vector in the same plane
  // form an orthonormal basis for the great circle of this nodal plane.
  final strikeNorth = cos(strike);
  final strikeEast = sin(strike);
  final strikeDown = 0.0;
  final normalNorth = -sin(dip) * sin(strike);
  final normalEast = sin(dip) * cos(strike);
  final normalDown = -cos(dip);
  var planeNorth = normalEast * strikeDown - normalDown * strikeEast;
  var planeEast = normalDown * strikeNorth - normalNorth * strikeDown;
  var planeDown = normalNorth * strikeEast - normalEast * strikeNorth;
  final planeLength = sqrt(
    planeNorth * planeNorth + planeEast * planeEast + planeDown * planeDown,
  );
  if (planeLength <= 1e-9) return const <ui.Path>[];
  planeNorth /= planeLength;
  planeEast /= planeLength;
  planeDown /= planeLength;

  final paths = <ui.Path>[];
  ui.Path? current;
  const samples = 720;
  for (var index = 0; index <= samples; index++) {
    final angle = 2.0 * pi * index / samples;
    final north = cos(angle) * strikeNorth + sin(angle) * planeNorth;
    final east = cos(angle) * strikeEast + sin(angle) * planeEast;
    final down = cos(angle) * strikeDown + sin(angle) * planeDown;
    if (down < -1e-6) {
      if (current != null) {
        paths.add(current);
        current = null;
      }
      continue;
    }

    final denominator = 1.0 + down;
    if (denominator <= 1e-9) continue;
    final point = Offset(
      center.dx + r * east / denominator,
      center.dy - r * north / denominator,
    );
    if (current == null) {
      current = ui.Path()..moveTo(point.dx, point.dy);
    } else {
      current.lineTo(point.dx, point.dy);
    }
  }
  if (current != null) paths.add(current);
  return paths;
}

class _StrikeDipRake {
  final double strike;
  final double dip;
  final double rake;

  const _StrikeDipRake(this.strike, this.dip, this.rake);

  static _StrikeDipRake? tryParse(String? value) {
    if (value == null) return null;
    final parts = value.split('/');
    if (parts.length != 3) return null;
    final strike = double.tryParse(parts[0].trim());
    final dip = double.tryParse(parts[1].trim());
    final rake = double.tryParse(parts[2].trim());
    if (strike == null || dip == null || rake == null) return null;
    if (!strike.isFinite || !dip.isFinite || !rake.isFinite) return null;
    if (dip < 0 || dip > 90) return null;
    return _StrikeDipRake(strike % 360, dip, rake);
  }
}

class _FocalMechanism {
  final double mnn;
  final double mee;
  final double mdd;
  final double mne;
  final double mnd;
  final double med;

  const _FocalMechanism({
    required this.mnn,
    required this.mee,
    required this.mdd,
    required this.mne,
    required this.mnd,
    required this.med,
  });

  static _FocalMechanism? tryParse(String? plane) {
    final parsed = _StrikeDipRake.tryParse(plane);
    if (parsed == null) return null;
    return fromStrikeDipRake(parsed.strike, parsed.dip, parsed.rake);
  }

  factory _FocalMechanism.fromMomentTensor(CmtMomentTensor tensor) {
    return _FocalMechanism(
      mnn: tensor.mnn,
      mee: tensor.mee,
      mdd: tensor.mdd,
      mne: tensor.mne,
      mnd: tensor.mnd,
      med: tensor.med,
    );
  }

  static _FocalMechanism fromStrikeDipRake(
    double strike,
    double dip,
    double rake,
  ) {
    final strikeRad = strike * pi / 180.0;
    final dipRad = dip * pi / 180.0;
    final rakeRad = rake * pi / 180.0;

    final normalN = -sin(dipRad) * sin(strikeRad);
    final normalE = sin(dipRad) * cos(strikeRad);
    final normalD = -cos(dipRad);

    final slipN =
        cos(rakeRad) * cos(strikeRad) +
        sin(rakeRad) * cos(dipRad) * sin(strikeRad);
    final slipE =
        cos(rakeRad) * sin(strikeRad) -
        sin(rakeRad) * cos(dipRad) * cos(strikeRad);
    final slipD = -sin(rakeRad) * sin(dipRad);

    return _FocalMechanism(
      mnn: 2.0 * slipN * normalN,
      mee: 2.0 * slipE * normalE,
      mdd: 2.0 * slipD * normalD,
      mne: slipN * normalE + normalN * slipE,
      mnd: slipN * normalD + normalN * slipD,
      med: slipE * normalD + normalE * slipD,
    );
  }

  double amplitude(double north, double east, double down) {
    return mnn * north * north +
        mee * east * east +
        mdd * down * down +
        2.0 * mne * north * east +
        2.0 * mnd * north * down +
        2.0 * med * east * down;
  }
}
