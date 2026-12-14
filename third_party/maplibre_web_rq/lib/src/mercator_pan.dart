import 'dart:math';

import 'package:maplibre_platform_interface/maplibre_platform_interface.dart';

/// The camera center of a Mercator map that moves the location drawn at one
/// screen point to another, given [center], the camera center now, and the
/// locations [from] and [to] now drawn at those two points.
///
/// This is how MapLibre GL JS puts a location at a point on a Mercator map,
/// before it constrains the resulting center. `easeTo` with a `center` and an
/// `offset` instead constrains that location as if it were the center, which
/// near `maxBounds` or the poles moves a location close to the edge of the
/// view by up to half a view.
Geographic mercatorPanCenter({
  required Geographic center,
  required Geographic from,
  required Geographic to,
}) {
  var dx = _x(from.lon) - _x(to.lon);
  // Takes the short way across the antimeridian.
  dx -= dx.roundToDouble();
  final x = _x(center.lon) + dx;
  final y = _y(center.lat) + _y(from.lat) - _y(to.lat);
  // Wraps into the main world, as GL JS does for a world that repeats.
  final x0 = x - x.floorToDouble();
  return Geographic(lon: x0 * 360 - 180, lat: _lat(y));
}

double _x(double lon) => (180 + lon) / 360;

double _y(double lat) =>
    (180 - 180 / pi * log(tan(pi / 4 + lat * pi / 360))) / 360;

double _lat(double y) => 360 / pi * atan(exp((180 - y * 360) * pi / 180)) - 90;
