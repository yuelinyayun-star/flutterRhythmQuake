import 'dart:math' as math;
import 'dart:ui' show Color;

import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import 'nied_resident_station_dots.dart';
import 'station_dot_painter_layer.dart';

enum NiedHybridDotKind { idle, missing, active }

enum NiedHybridBucket { idle, missing, dynamic }

typedef NiedHybridDot = ({int id, StationDot dot, NiedHybridDotKind kind});
typedef NiedHybridState = ({int id, Map<String, Object?> state});

/// Experimental planner only, not mounted by the app. It separates static
/// idle/missing dots from state-dependent paint, but keeps any potentially
/// overlapping mixed component together to preserve legacy stacking.
/// All layers must share one MapLibre style and one GeoJSON source.
class NiedHybridStationPlan {
  const NiedHybridStationPlan._(
    this.stationDots,
    this.buckets,
    this.minZoom,
    this.maxZoom,
    this.epoch,
  );

  final List<NiedHybridDot> stationDots;
  final List<NiedHybridBucket> buckets;
  final double minZoom, maxZoom;
  final int epoch;

  bool covers(double zoom) => zoom >= minZoom && zoom <= maxZoom;
  int count(NiedHybridBucket bucket) =>
      buckets.where((b) => b == bucket).length;

  static NiedHybridStationPlan? build(
    List<NiedHybridDot> dots, {
    required double minZoom,
    required double maxZoom,
    required int epoch,
  }) {
    if (!minZoom.isFinite ||
        !maxZoom.isFinite ||
        minZoom < 3 ||
        maxZoom > 18 ||
        maxZoom < minZoom ||
        epoch <= 0 ||
        epoch > 0x7fffffff ||
        dots.length > 8192)
      return null;
    final ids = <int>{};
    if (dots.any(
      (d) =>
          d.id < 0 ||
          d.id > 9007199254740991 ||
          !ids.add(d.id) ||
          !_isProjectable(d.dot.coordinate),
    ))
      return null;

    // The original layout does not specify circle-sort-key. If two points'
    // padded footprints can touch anywhere within this zoom range, only
    // keeping them in the same style layer preserves their original order.
    final zoom = maxZoom - 1; // native 512 tiles vs Flutter 256 tiles
    final outer =
        _interpolate(_radiusStops, zoom) + _interpolate(_strokeStops, zoom);
    // Per-circle margin covers antialiasing/overscaled GeoJSON quantization.
    // Use maximum radius at the upper bound and minimum world scale at lower.
    final cutoff = 2 * (outer + 2) / (256 * math.pow(2, minZoom));
    final bins = (1 / cutoff).floor().clamp(1, 1 << 23);
    final cells = <(int, int), List<int>>{};
    final positions = <(double, double)>[];
    final union = _Union(dots.length);
    var pairs = 0;
    for (var i = 0; i < dots.length; i++) {
      final (x, y) = _mercator(dots[i].dot.coordinate);
      final bx = (x * bins).floor() % bins, by = (y * bins).floor();
      final neighbors = <(int, int)>{
        for (var yy = -1; yy <= 1; yy++)
          for (var xx = -1; xx <= 1; xx++) ((bx + xx) % bins, by + yy),
      };
      for (final cell in neighbors) {
        for (final previous in cells[cell] ?? const <int>[]) {
          if (++pairs > 2000000) return null; // refuse pathological catalogues
          final (px, py) = positions[previous];
          final dx = (x - px).abs();
          if (math.min(dx, 1 - dx) <= cutoff && (y - py).abs() <= cutoff) {
            union.join(i, previous);
          }
        }
      }
      positions.add((x, y));
      (cells[(bx, by)] ??= []).add(i);
    }

    final components = <int, NiedHybridBucket>{};
    for (var i = 0; i < dots.length; i++) {
      final root = union.parent(i);
      final wanted = switch (dots[i].kind) {
        NiedHybridDotKind.idle => NiedHybridBucket.idle,
        NiedHybridDotKind.missing => NiedHybridBucket.missing,
        NiedHybridDotKind.active => NiedHybridBucket.dynamic,
      };
      final previous = components[root];
      components[root] = previous == null || previous == wanted
          ? wanted
          : NiedHybridBucket.dynamic;
    }
    return NiedHybridStationPlan._(
      List.unmodifiable(dots),
      List.unmodifiable([
        for (var i = 0; i < dots.length; i++) components[union.parent(i)]!,
      ]),
      minZoom,
      maxZoom,
      epoch,
    );
  }

  /// Null means a shared GeoJSON refresh with a new epoch is required,
  /// not asynchronous separate sources or partial paint of a membership switch.
  List<NiedHybridState>? changesFrom(NiedHybridStationPlan previous) {
    if (previous.epoch != epoch ||
        previous.stationDots.length != stationDots.length)
      return null;
    final changes = <NiedHybridState>[];
    for (var i = 0; i < stationDots.length; i++) {
      final a = stationDots[i], b = previous.stationDots[i];
      if (a.id != b.id ||
          a.dot.coordinate != b.dot.coordinate ||
          buckets[i] != previous.buckets[i])
        return null;
      if (identical(a.dot, b.dot)) continue;
      final oldPaint = ResidentStationDotSnapshot.paintOf(b.dot);
      final newPaint = ResidentStationDotSnapshot.paintOf(a.dot);
      if (oldPaint == newPaint) continue;
      if (buckets[i] != NiedHybridBucket.dynamic) return null;
      // Write the complete paint along with the new stamp. Merging just one
      // property can revive another field that remains from a retired epoch.
      changes.add((id: a.id, state: _properties(newPaint, epoch)));
    }
    return changes;
  }

  Map<String, Object?> geoJson() => {
    'type': 'FeatureCollection',
    'features': [
      for (var i = 0; i < stationDots.length; i++)
        {
          'type': 'Feature',
          'id': stationDots[i].id,
          'geometry': {
            'type': 'Point',
            'coordinates': [
              stationDots[i].dot.coordinate.longitude,
              stationDots[i].dot.coordinate.latitude,
            ],
          },
          'properties': {
            'bucket': buckets[i].index,
            ..._properties(
              ResidentStationDotSnapshot.paintOf(stationDots[i].dot),
              epoch,
            ),
          },
        },
    ],
  };

  /// Layers reference the same ordered features and camera. Only the dynamic
  /// filter has feature-state paint; static buckets use the old GeoJSON paint.
  List<ml.StyleLayer> buildLayers({
    required String sourceId,
    required String layerPrefix,
  }) => [
    for (final b in NiedHybridBucket.values)
      _buildBucketLayer(b, sourceId, '${layerPrefix}_${b.name}'),
  ];

  static ml.CircleStyleLayer _buildBucketLayer(
    NiedHybridBucket bucket,
    String sourceId,
    String id,
  ) {
    final layer =
        buildStationDotCircleStyle(
            id: id,
            sourceId: sourceId,
            sizeWithCameraZoom: true,
          )
          ..filter = ml.Expression<bool>.raw([
            '==',
            ['get', 'bucket'],
            bucket.index,
          ]);
    if (bucket != NiedHybridBucket.dynamic) return layer;
    final color = ml.Expression<Color>.raw(['to-color', _epochPaint('c')]);
    layer
      ..color = color
      ..strokeColor = color
      ..opacity = ml.Expression<num>.raw(['number', _epochPaint('fo'), 0])
      ..strokeOpacity = ml.Expression<num>.raw([
        'number',
        _epochPaint('bo'),
        0,
      ]);
    return layer;
  }

  static Object _epochPaint(String key) => [
    'case',
    [
      '==',
      ['get', 'epoch'],
      ['feature-state', 'epoch'],
    ],
    [
      'coalesce',
      ['feature-state', key],
      ['get', key],
    ],
    ['get', key],
  ];

  static Map<String, Object?> _properties(ResidentDotPaint paint, int epoch) =>
      {'epoch': epoch, 'c': paint.color, 'fo': paint.fill, 'bo': paint.stroke};

  // These stops mirror buildStationDotCircleStyle. Deliberately add any new
  // larger size stops here too before allowing the matching zoom range.
  static const _radiusStops = [
    (2.0, .275),
    (2.2, .37),
    (6.0, 1.90),
    (8.947368421052632, 3.30),
    (13.0, 5.20),
  ];
  static const _strokeStops = [(2.2, .35), (6.0, .90), (13.0, 1.10)];

  static double _interpolate(List<(double, double)> stops, double zoom) {
    if (zoom <= stops.first.$1) return stops.first.$2;
    for (var i = 1; i < stops.length; i++) {
      final (x, y) = stops[i];
      final (px, py) = stops[i - 1];
      if (zoom <= x) return py + (y - py) * (zoom - px) / (x - px);
    }
    return stops.last.$2;
  }

  static bool _isProjectable(LatLng p) =>
      p.latitude.isFinite &&
      p.longitude.isFinite &&
      p.latitude.abs() <= 85.0511287798066;

  static (double, double) _mercator(LatLng p) {
    final sine = math.sin(p.latitude * math.pi / 180);
    return (
      ((p.longitude + 180) / 360) % 1,
      0.5 - math.log((1 + sine) / (1 - sine)) / (4 * math.pi),
    );
  }
}

class _Union {
  _Union(int length)
    : _roots = List<int>.generate(length, (i) => i),
      _size = List<int>.filled(length, 1);
  final List<int> _roots, _size;
  int parent(int i) {
    while (_roots[i] != i) {
      _roots[i] = _roots[_roots[i]];
      i = _roots[i];
    }
    return i;
  }

  void join(int a, int b) {
    a = parent(a);
    b = parent(b);
    if (a == b) return;
    if (_size[a] < _size[b]) {
      final old = a;
      a = b;
      b = old;
    }
    _roots[b] = a;
    _size[a] += _size[b];
  }
}
