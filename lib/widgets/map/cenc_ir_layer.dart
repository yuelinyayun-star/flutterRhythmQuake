import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import 'cut17_product_geojson_group.dart';
import 'vector_basemap_gpu_overlays.dart';
import '../../models/cenc_ir_data.dart';
import '../../core/intensity_calculator.dart';
import '../../core/utils/world_wrap.dart';
import 'intensity_fill_layer.dart';
import '../../core/utils/topojson_loader.dart';

@visibleForTesting
double cencIrStationRadiusForZoom(double zoom) {
  final overview = ((zoom - 3.2) / 3.8).clamp(0.0, 1.0).toDouble();
  return 8.0 + overview * 2.0;
}

@visibleForTesting
double cencIrRomanFontSize(double radius, int length) {
  final scale = switch (length) {
    <= 1 => 1.34,
    2 => 1.08,
    3 => 0.90,
    _ => 0.70,
  };
  return (radius * scale).clamp(6.4, 12.0).toDouble();
}

@visibleForTesting
bool cencIrLayerDataChanged(CencIrData previous, CencIrData current) {
  return !identical(previous, current);
}

class CencIrLayer extends StatelessWidget {
  final CencIrData? data;
  final ValueChanged<List<TopoJsonRegion>>? onInformationGeometry;
  final ValueChanged<InformationFillSummary>? onInformationFillSummary;

  const CencIrLayer({
    super.key,
    this.data,
    this.onInformationGeometry,
    this.onInformationFillSummary,
  });

  static bool hasContourFill(BuildContext context, CencIrData data) {
    if (data.contourGeojson == null) return false;
    return _painter(context, data)._contours().pathsByIntensity.values.any(
      (contour) => !contour.bounds.isEmpty,
    );
  }

  static CencIrPainter _painter(BuildContext context, CencIrData data) {
    final mediaSize = MediaQuery.of(context).size;
    final compact =
        mediaSize.shortestSide < 700 ||
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    return CencIrPainter(
      data: data,
      camera: MapCamera.of(context),
      compact: compact,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (data == null) return const SizedBox.shrink();
    return Stack(
      children: [
        IntensityFillLayer.cencObserved(
          data: data!,
          onInformationGeometry: onInformationGeometry,
          onInformationFillSummary: onInformationFillSummary,
        ),
        if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context))
          _NativeCencIr(key: ObjectKey(data), painter: _painter(context, data!))
        else
          CustomPaint(
            painter: _painter(context, data!),
            size: Size.infinite,
            isComplex: true,
            willChange: false,
          ),
      ],
    );
  }
}

class CencIrPainter extends CustomPainter {
  final CencIrData data;
  final MapCamera camera;
  final bool compact;

  CencIrPainter({
    required this.data,
    required this.camera,
    required this.compact,
  });

  static const int _maxVisibleStations = 900;
  static const int _maxStationLabels = 120;
  static const int _maxCompactStations = 900;
  static const List<String> _csisRomanLabels = [
    'N',
    'I',
    'II',
    'III',
    'IV',
    'V',
    'VI',
    'VII',
    'VIII',
    'IX',
    'X',
    'XI',
    'XII',
  ];
  static final _CencContourPathCache _contourPathCache = _CencContourPathCache(
    maxEntries: 10,
  );

  @override
  void paint(Canvas canvas, Size size) {
    _drawContours(canvas, size);
    _drawEpicenter(canvas, size);
    _drawStationIntensities(canvas, size);
  }

  /// 绘制光晕效果（与 history_marker_layer 统一 UI 震中红叉一致）
  void _drawCrosshairGlow(Canvas canvas, Offset center) {
    final glowPaint = Paint()
      ..color = Colors.red.withValues(alpha: 0.25)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 8.0
      ..strokeCap = StrokeCap.round;

    const s = 16.0;
    canvas.drawLine(
      Offset(center.dx - s, center.dy - s),
      Offset(center.dx + s, center.dy + s),
      glowPaint,
    );
    canvas.drawLine(
      Offset(center.dx + s, center.dy - s),
      Offset(center.dx - s, center.dy + s),
      glowPaint,
    );
  }

  /// 绘制十字标记（与 history_marker_layer 统一 UI 震中红叉一致）
  void _drawCrosshair(Canvas canvas, Offset center) {
    final paint = Paint()
      ..color = Colors.red
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;

    const s = 14.0;
    canvas.drawLine(
      Offset(center.dx - s, center.dy - s),
      Offset(center.dx + s, center.dy + s),
      paint,
    );
    canvas.drawLine(
      Offset(center.dx + s, center.dy - s),
      Offset(center.dx - s, center.dy + s),
      paint,
    );

    final dotPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;
    canvas.drawCircle(center, 3.0, dotPaint);
  }

  void _drawEpicenter(Canvas canvas, Size size) {
    final epicenter = WorldWrap.latLngClosestToCamera(
      LatLng(data.epiLat, data.epiLon),
      camera,
    );
    final offset = camera.getOffsetFromOrigin(epicenter);
    if (offset.dx < -100 ||
        offset.dx > size.width + 100 ||
        offset.dy < -100 ||
        offset.dy > size.height + 100) {
      return;
    }

    // 与 history_marker_layer 中统一 UI 传入的震中红叉样式保持一致
    _drawCrosshairGlow(canvas, offset);
    _drawCrosshair(canvas, offset);

    if (compact) return;

    final tp = TextPainter(
      text: TextSpan(
        text: data.locName.isNotEmpty ? data.locName : '震中',
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          shadows: [Shadow(color: Colors.black54, blurRadius: 4)],
        ),
      ),
      textDirection: TextDirection.ltr,
    );
    tp.layout();
    tp.paint(
      canvas,
      Offset(offset.dx - tp.width / 2, offset.dy - 26 - tp.height),
    );
  }

  _CachedCencContours _contours() {
    final geojson = data.contourGeojson;
    if (geojson == null) return const _CachedCencContours.empty();

    final cacheKey = _CencContourCacheKey(
      eventId: data.uniEventId,
      geojsonIdentity: identityHashCode(geojson),
      zoomKey: (camera.zoom * 1000).round(),
      compact: compact,
    );
    return _contourPathCache.getOrBuild(
      cacheKey,
      () => _buildContourPaths(geojson),
    );
  }

  void _drawContours(Canvas canvas, Size size) {
    final contours = _contours();
    if (contours.pathsByIntensity.isEmpty) return;

    final origin = camera.pixelOrigin;
    final clipRect = Offset.zero & size;
    final visibleGlobal = Rect.fromLTWH(
      origin.dx,
      origin.dy,
      size.width,
      size.height,
    ).inflate(4);

    canvas.save();
    canvas.clipRect(clipRect);
    canvas.translate(-origin.dx, -origin.dy);

    for (final entry in contours.pathsByIntensity.entries) {
      final intensity = entry.key;
      final contourPath = entry.value;
      if (contourPath.bounds.isEmpty ||
          !contourPath.bounds.overlaps(visibleGlobal)) {
        continue;
      }

      final color = _getIntensityColor(intensity);
      final fillPaint = Paint()
        ..color = color.withValues(alpha: 0.08)
        ..style = PaintingStyle.fill;
      canvas.drawPath(contourPath.path, fillPaint);

      final strokePaint = Paint()
        ..color = color.withValues(alpha: 0.45)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2;
      canvas.drawPath(contourPath.path, strokePaint);
    }

    canvas.restore();
  }

  _CachedCencContours _buildContourPaths(Map<String, dynamic> geojson) {
    final features = geojson['features'];
    if (features is! List) return const _CachedCencContours.empty();

    final pathBuilders = <int, ui.Path>{};

    for (final feature in features) {
      if (feature is! Map) continue;
      final properties = feature['properties'];
      final geometry = feature['geometry'];

      if (geometry is! Map) continue;
      final geomType = geometry['type']?.toString();
      final coordinates = geometry['coordinates'];

      double intensity = 0;
      if (properties is Map) {
        intensity =
            double.tryParse(properties['intensity']?.toString() ?? '') ?? 0;
      }

      if (intensity <= 0) continue;
      final intensityKey = intensity.round().clamp(1, 12);
      final path = pathBuilders.putIfAbsent(
        intensityKey,
        () => ui.Path()..fillType = ui.PathFillType.evenOdd,
      );

      if (geomType == 'Polygon' &&
          coordinates is List &&
          coordinates.isNotEmpty) {
        _addPolygon(path, coordinates);
      } else if (geomType == 'MultiPolygon' && coordinates is List) {
        for (final polygon in coordinates) {
          if (polygon is List && polygon.isNotEmpty) {
            _addPolygon(path, polygon);
          }
        }
      }
    }

    if (pathBuilders.isEmpty) return const _CachedCencContours.empty();

    final pathsByIntensity = <int, _CachedCencContourPath>{};
    final intensities = pathBuilders.keys.toList()..sort();
    for (final intensity in intensities) {
      final path = pathBuilders[intensity]!;
      pathsByIntensity[intensity] = _CachedCencContourPath(
        path: path,
        bounds: path.getBounds(),
      );
    }
    return _CachedCencContours(pathsByIntensity);
  }

  void _addPolygon(ui.Path path, List coordinates) {
    for (final ring in coordinates) {
      if (ring is! List || ring.length < 3) continue;
      _addRing(path, ring);
    }
  }

  void _addRing(ui.Path path, List ring) {
    var first = true;
    var validPoints = 0;
    final stride = _ringPointStride(ring.length);

    for (var i = 0; i < ring.length; i += stride) {
      final point = ring[i];
      final latLng = _parseGeoJsonPoint(point);
      if (latLng == null) continue;
      final offset = camera.projectAtZoom(latLng);

      if (!offset.dx.isFinite || !offset.dy.isFinite) continue;

      if (first) {
        path.moveTo(offset.dx, offset.dy);
        first = false;
      } else {
        path.lineTo(offset.dx, offset.dy);
      }
      validPoints++;
    }

    if (stride > 1 && (ring.length - 1) % stride != 0) {
      final latLng = _parseGeoJsonPoint(ring.last);
      if (latLng != null) {
        final offset = camera.projectAtZoom(latLng);
        if (offset.dx.isFinite && offset.dy.isFinite) {
          path.lineTo(offset.dx, offset.dy);
          validPoints++;
        }
      }
    }

    if (validPoints >= 3) {
      path.close();
    }
  }

  int _ringPointStride(int pointCount) {
    final budget = switch (camera.zoom) {
      < 4.0 => compact ? 60 : 120,
      < 5.0 => compact ? 100 : 220,
      < 6.0 => compact ? 160 : 360,
      < 8.0 => compact ? 260 : 700,
      _ => compact ? 420 : 1200,
    };
    return math.max(1, (pointCount / budget).ceil());
  }

  LatLng? _parseGeoJsonPoint(Object? point) {
    if (point is! List || point.length < 2) return null;
    final lon = double.tryParse(point[0].toString());
    final lat = double.tryParse(point[1].toString());
    if (lon == null || lat == null) return null;
    if (lat < -90 || lat > 90 || lon < -180 || lon > 180) return null;
    return LatLng(lat, lon);
  }

  void _drawStationIntensities(Canvas canvas, Size size) {
    final visibleStations = _visibleStations(size);
    final drawLabels =
        !compact &&
        camera.zoom >= 6.2 &&
        visibleStations.length <= _maxStationLabels;

    var drawn = 0;
    final maxToDraw = _stationDrawLimit();
    final stationCount = math.min(visibleStations.length, maxToDraw);
    final radius = _stationRadius();
    final styles = <int, _CencStationStyle>{};
    final buckets = <int, List<_CencStationDrawItem>>{};
    for (var index = 0; index < stationCount; index++) {
      final station = visibleStations[index];
      final level = _csisLevel(station.intensity);
      final offset = camera.getOffsetFromOrigin(
        LatLng(station.latitude, station.longitude),
      );
      (buckets[level] ??= []).add(_CencStationDrawItem(offset, station));
      drawn++;
    }

    for (var level = 0; level <= 12; level++) {
      final items = buckets[level];
      if (items == null) continue;
      final style = _stationStyle(level, radius, styles);
      for (final item in items) {
        _drawStationDot(canvas, item, drawLabels, style);
      }
    }

    if (!compact && drawn < visibleStations.length && camera.zoom >= 5.5) {
      _drawOverflowHint(canvas, size, visibleStations.length - drawn);
    }
  }

  List<InstrumentIntensity> _visibleStations(Size size) {
    final visible = <InstrumentIntensity>[];
    for (final station in data.instrumentIntensities) {
      if (!station.hasUsableCoordinate) continue;
      final offset = camera.getOffsetFromOrigin(
        LatLng(station.latitude, station.longitude),
      );
      if (offset.dx < -50 ||
          offset.dx > size.width + 50 ||
          offset.dy < -50 ||
          offset.dy > size.height + 50) {
        continue;
      }
      visible.add(station);
    }
    visible.sort((a, b) => b.intensity.compareTo(a.intensity));
    return visible;
  }

  int _stationDrawLimit() {
    if (compact) {
      if (camera.zoom < 4.5) return 260;
      if (camera.zoom < 5.5) return 450;
      if (camera.zoom < 6.5) return 650;
      return _maxCompactStations;
    }
    if (camera.zoom < 4.5) return 260;
    if (camera.zoom < 5.5) return 450;
    if (camera.zoom < 6.5) return 650;
    return _maxVisibleStations;
  }

  void _drawStationDot(
    Canvas canvas,
    _CencStationDrawItem item,
    bool drawLabels,
    _CencStationStyle style,
  ) {
    final offset = item.offset;
    final station = item.station;

    canvas.drawCircle(offset, style.radius, style.fillPaint);
    canvas.drawCircle(offset, style.radius, style.borderPaint);

    style.textPainter.paint(
      canvas,
      Offset(
        offset.dx - style.textPainter.width / 2,
        offset.dy + style.textTopOffset,
      ),
    );

    if (!drawLabels) return;

    final lines = <String>[];
    if (station.stationName.isNotEmpty) {
      lines.add(station.stationName);
    }
    if (station.pga != null || station.pgv != null) {
      final parts = <String>[];
      if (station.pga != null) {
        parts.add('PGA:${station.pga!.toStringAsFixed(1)}');
      }
      if (station.pgv != null) {
        parts.add('PGV:${station.pgv!.toStringAsFixed(1)}');
      }
      if (parts.isNotEmpty) lines.add(parts.join(' '));
    }
    if (lines.isEmpty) return;

    final labelY = offset.dy + style.radius + 4;
    for (var i = 0; i < lines.length; i++) {
      final lp = TextPainter(
        text: TextSpan(
          text: lines[i],
          style: TextStyle(
            color: Colors.white.withValues(alpha: i == 0 ? 1.0 : 0.75),
            fontSize: i == 0 ? 11 : 9.5,
            fontWeight: i == 0 ? FontWeight.w600 : FontWeight.w400,
            shadows: const [Shadow(color: Colors.black87, blurRadius: 2.5)],
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      lp.paint(canvas, Offset(offset.dx - lp.width / 2, labelY + i * 14));
    }
  }

  void _drawOverflowHint(Canvas canvas, Size size, int hiddenCount) {
    final textPainter = TextPainter(
      text: TextSpan(
        text: '+$hiddenCount',
        style: TextStyle(
          color: Colors.white.withValues(alpha: 0.72),
          fontSize: 11,
          fontWeight: FontWeight.w700,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    textPainter.paint(
      canvas,
      Offset(size.width - textPainter.width - 12, size.height - 28),
    );
  }

  int _csisLevel(double intensity) {
    if (!intensity.isFinite) return 0;
    return intensity.round().clamp(0, 12).toInt();
  }

  String _csisRomanLabel(int level) {
    return _csisRomanLabels[level.clamp(0, _csisRomanLabels.length - 1)];
  }

  double _romanFontSize(double radius, int length) {
    return cencIrRomanFontSize(radius, length);
  }

  Color _getIntensityColor(int level) {
    return Color(IntensityCalculator.getCsisColor(level));
  }

  _CencStationStyle _stationStyle(
    int level,
    double radius,
    Map<int, _CencStationStyle> styles,
  ) {
    return styles.putIfAbsent(level, () {
      final color = _getIntensityColor(level);
      final intText = _csisRomanLabel(level);
      final labelColor = _labelColor(color);
      final fontSize = _romanFontSize(radius, intText.length);
      final textPainter = TextPainter(
        text: TextSpan(
          text: intText,
          style: TextStyle(
            color: labelColor,
            fontFamily: 'JetBrainsMono',
            fontSize: fontSize,
            fontWeight: FontWeight.w900,
            height: 1.0,
          ),
        ),
        textDirection: TextDirection.ltr,
        textAlign: TextAlign.center,
      )..layout();
      final textTopOffset = -textPainter.height / 2 + fontSize * 0.06;
      return _CencStationStyle(
        radius: radius,
        fillPaint: Paint()
          ..color = color
          ..style = PaintingStyle.fill,
        borderPaint: Paint()
          ..color = Colors.white.withValues(alpha: 0.8)
          ..style = PaintingStyle.stroke
          ..strokeWidth = (radius * 0.19).clamp(1.5, 1.9),
        textPainter: textPainter,
        textTopOffset: textTopOffset,
      );
    });
  }

  double _stationRadius() {
    return cencIrStationRadiusForZoom(camera.zoom);
  }

  Color _labelColor(Color background) {
    return background.computeLuminance() > 0.42 ? Colors.black : Colors.white;
  }

  @override
  bool shouldRepaint(covariant CencIrPainter oldDelegate) {
    return cencIrLayerDataChanged(oldDelegate.data, data) ||
        oldDelegate.camera != camera ||
        oldDelegate.compact != compact;
  }
}

class _CencStationDrawItem {
  final Offset offset;
  final InstrumentIntensity station;

  const _CencStationDrawItem(this.offset, this.station);
}

class _CencStationStyle {
  final double radius;
  final Paint fillPaint;
  final Paint borderPaint;
  final TextPainter textPainter;
  final double textTopOffset;

  const _CencStationStyle({
    required this.radius,
    required this.fillPaint,
    required this.borderPaint,
    required this.textPainter,
    required this.textTopOffset,
  });
}

class _CencContourPathCache {
  final int maxEntries;
  final LinkedHashMap<_CencContourCacheKey, _CachedCencContours> _entries =
      LinkedHashMap<_CencContourCacheKey, _CachedCencContours>();

  _CencContourPathCache({required this.maxEntries});

  _CachedCencContours getOrBuild(
    _CencContourCacheKey key,
    _CachedCencContours Function() builder,
  ) {
    final cached = _entries.remove(key);
    if (cached != null) {
      _entries[key] = cached;
      return cached;
    }

    final built = builder();
    _entries[key] = built;
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    return built;
  }
}

class _CencContourCacheKey {
  final String eventId;
  final int geojsonIdentity;
  final int zoomKey;
  final bool compact;

  const _CencContourCacheKey({
    required this.eventId,
    required this.geojsonIdentity,
    required this.zoomKey,
    required this.compact,
  });

  @override
  bool operator ==(Object other) {
    return other is _CencContourCacheKey &&
        other.eventId == eventId &&
        other.geojsonIdentity == geojsonIdentity &&
        other.zoomKey == zoomKey &&
        other.compact == compact;
  }

  @override
  int get hashCode => Object.hash(eventId, geojsonIdentity, zoomKey, compact);
}

class _CachedCencContours {
  final Map<int, _CachedCencContourPath> pathsByIntensity;

  const _CachedCencContours(this.pathsByIntensity);

  const _CachedCencContours.empty() : pathsByIntensity = const {};
}

class _CachedCencContourPath {
  final ui.Path path;
  final Rect bounds;

  const _CachedCencContourPath({required this.path, required this.bounds});
}

class _NativeCencIr extends StatefulWidget {
  const _NativeCencIr({super.key, required this.painter});
  final CencIrPainter painter;
  @override
  State<_NativeCencIr> createState() => _NativeCencIrState();
}

class _NativeCencIrState extends State<_NativeCencIr> {
  CencIrPainter get p => widget.painter;
  late final Map<InstrumentIntensity, int> _index = {
    for (var i = 0; i < p.data.instrumentIntensities.length; i++)
      p.data.instrumentIntensities[i]: i,
  };
  Object? _contourKey;
  List<Map<String, Object?>> _paths = [];
  // For overlapping rings in one intensity class, the Canvas used a single
  // even-odd path, not alpha blending per incoming polygon. Slice in projected
  // Mercator space at vertices and edge intersections; retain original rings
  // separately for strokes. No geometry sampling apart from the legacy stride.
  List<List<List<List<double>>>> _evenOdd(List<List<LatLng>> rings) {
    final camera = p.camera;
    final edges = <({Offset a, Offset b})>[];
    final ys = <double>{};
    for (final ring in rings) {
      final v = ring.map((ll) => camera.projectAtZoom(ll, 0)).toList();
      for (var i = 0; i < v.length; i++) {
        final a = v[i], b = v[(i + 1) % v.length];
        if (a.dy == b.dy) continue;
        edges.add(a.dy < b.dy ? (a: a, b: b) : (a: b, b: a));
        ys.add(a.dy);
        ys.add(b.dy);
      }
    }
    double xAt(({Offset a, Offset b}) e, double y) =>
        e.a.dx + (y - e.a.dy) * (e.b.dx - e.a.dx) / (e.b.dy - e.a.dy);
    edges.sort((a, b) => a.a.dy.compareTo(b.a.dy));
    for (var i = 0; i < edges.length; i++) {
      final a = edges[i];
      for (var j = i + 1; j < edges.length; j++) {
        final b = edges[j];
        if (b.a.dy >= a.b.dy) break;
        final lo = b.a.dy, hi = math.min(a.b.dy, b.b.dy);
        final dl = xAt(a, lo) - xAt(b, lo), dh = xAt(a, hi) - xAt(b, hi);
        if (dl * dh < 0) ys.add(lo + (hi - lo) * (dl / (dl - dh)));
      }
    }
    final levels = ys.toList()..sort(), polys = <List<List<List<double>>>>[];
    final active = <({Offset a, Offset b})>[];
    var index = 0;
    List<double> xy(double x, double y) {
      final ll = camera.unprojectAtZoom(Offset(x, y), 0);
      return [ll.longitude, ll.latitude];
    }

    for (var i = 1; i < levels.length; i++) {
      final lo = levels[i - 1], hi = levels[i], mid = (lo + hi) / 2;
      active.removeWhere((e) => e.b.dy <= lo);
      while (index < edges.length && edges[index].a.dy <= lo) {
        final e = edges[index++];
        if (e.b.dy > lo) active.add(e);
      }
      active.sort((a, b) => xAt(a, mid).compareTo(xAt(b, mid)));
      for (var j = 1; j < active.length; j += 2) {
        final a = active[j - 1], b = active[j];
        if (xAt(a, mid) >= xAt(b, mid)) continue;
        final v = xy(xAt(a, lo), lo);
        polys.add([
          [v, xy(xAt(b, lo), lo), xy(xAt(b, hi), hi), xy(xAt(a, hi), hi), v],
        ]);
      }
    }
    return polys;
  }

  List<Map<String, Object?>> _contours() {
    final geo = p.data.contourGeojson?['features'];
    if (geo is! List) return [];
    final by = <int, List<List<LatLng>>>{};
    for (final f in geo) {
      if (f is! Map) continue;
      final g = f['geometry'], props = f['properties'];
      if (g is! Map || props is! Map) continue;
      final raw = double.tryParse(props['intensity'].toString()) ?? 0;
      if (!raw.isFinite || raw <= 0) continue;
      final v = g['coordinates'];
      if (v is! List) continue;
      final polys = g['type'] == 'Polygon'
          ? [v]
          : g['type'] == 'MultiPolygon'
          ? v
          : const [];
      for (final poly in polys) {
        if (poly is! List) continue;
        for (final ring in poly) {
          if (ring is! List || ring.length < 3) continue;
          final stride = p._ringPointStride(ring.length);
          final out = <LatLng>[];
          for (var i = 0; i < ring.length; i += stride) {
            final ll = p._parseGeoJsonPoint(ring[i]);
            if (ll != null) out.add(ll);
          }
          if ((ring.length - 1) % stride != 0) {
            final ll = p._parseGeoJsonPoint(ring.last);
            if (ll != null) out.add(ll);
          }
          if (out.length >= 3) (by[raw.round().clamp(1, 12)] ??= []).add(out);
        }
      }
    }
    final out = <Map<String, Object?>>[];
    for (final level in by.keys.toList()..sort()) {
      final rings = by[level]!, box = <List<List<List<double>>>>[];
      box.addAll(_evenOdd(rings));
      final color = VectorBasemapGpuOverlayController.rgbHex(
        p._getIntensityColor(level),
      );
      if (box.isNotEmpty) {
        out.add(
          productFeature('MultiPolygon', box, {'f': level, 'color': color}),
        );
      }
      for (final r in rings) {
        out.add(
          productFeature('LineString', productLine(r, close: true), {
            'b': level,
            'color': color,
          }),
        );
      }
    }
    return out;
  }

  ProductSprite _bake(
    Size size,
    double dpr,
    void Function(Canvas, Offset) paint,
  ) {
    final w = math.max(1, (size.width * dpr).ceil()),
        h = math.max(1, (size.height * dpr).ceil());
    final rec = ui.PictureRecorder(), canvas = Canvas(rec)..scale(dpr);
    paint(canvas, Offset(w / (2 * dpr), h / (2 * dpr)));
    final pic = rec.endRecording(), image = pic.toImageSync(w, h);
    pic.dispose();
    return (image: image, pixelRatio: dpr, sdf: false);
  }

  ProductSprite _disc(int level, double dpr) =>
      _bake(const Size.square(24), dpr, (canvas, c) {
        canvas.drawCircle(c, 10, Paint()..color = p._getIntensityColor(level));
        canvas.drawCircle(
          c,
          10,
          Paint()
            ..color = Colors.white.withValues(alpha: .8)
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.9,
        );
      });
  ProductSprite _roman(int level, double dpr) {
    final tp = TextPainter(
      text: TextSpan(
        text: p._csisRomanLabel(level),
        style: TextStyle(
          color: p._labelColor(p._getIntensityColor(level)),
          fontFamily: 'JetBrainsMono',
          fontSize: 12,
          fontWeight: FontWeight.w900,
          height: 1,
        ),
      ),
      textDirection: TextDirection.ltr,
      textAlign: TextAlign.center,
    )..layout();
    final img = _bake(
      Size(tp.width + 6, tp.height + 8),
      dpr,
      (canvas, c) =>
          tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2 - 12 * .06)),
    );
    tp.dispose();
    return img;
  }

  List<String> _texts(InstrumentIntensity station) {
    final parts = <String>[
      if (station.pga != null) 'PGA:${station.pga!.toStringAsFixed(1)}',
      if (station.pgv != null) 'PGV:${station.pgv!.toStringAsFixed(1)}',
    ];
    return [
      if (station.stationName.isNotEmpty) station.stationName,
      if (parts.isNotEmpty) parts.join(' '),
    ];
  }

  ProductSprite _stationText(List<String> lines, double dpr) {
    final ts = [
      for (var i = 0; i < lines.length; i++)
        TextPainter(
          text: TextSpan(
            text: lines[i],
            style: TextStyle(
              color: Colors.white.withValues(alpha: i == 0 ? 1 : .75),
              fontSize: i == 0 ? 11 : 9.5,
              fontWeight: i == 0 ? FontWeight.w600 : FontWeight.w400,
              shadows: const [Shadow(color: Colors.black87, blurRadius: 2.5)],
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout(),
    ];
    final h = ts.last.height + (ts.length - 1) * 14;
    final img = _bake(
      Size(ts.fold<double>(0, (w, t) => math.max(w, t.width)) + 12, h * 2 + 12),
      dpr,
      (cv, c) {
        for (var i = 0; i < ts.length; i++) {
          ts[i].paint(cv, c + Offset(-ts[i].width / 2, i * 14));
        }
      },
    );
    for (final t in ts) {
      t.dispose();
    }
    return img;
  }

  ProductSprite _epicenter(double dpr) {
    final str = p.data.locName.isNotEmpty ? p.data.locName : '震中';
    final tp = TextPainter(
      text: TextSpan(
        text: str,
        style: const TextStyle(
          color: Colors.white,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          shadows: [Shadow(color: Colors.black54, blurRadius: 4)],
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    final img = _bake(
      p.compact
          ? const Size.square(44)
          : Size(math.max(44, tp.width + 16), 2 * (26 + tp.height + 8)),
      dpr,
      (canvas, c) {
        p._drawCrosshairGlow(canvas, c);
        p._drawCrosshair(canvas, c);
        if (!p.compact) {
          tp.paint(canvas, c + Offset(-tp.width / 2, -26 - tp.height));
        }
      },
    );
    tp.dispose();
    return img;
  }

  @override
  Widget build(BuildContext context) {
    final zoom = p.camera.zoom, dpr = MediaQuery.devicePixelRatioOf(context);
    final step = zoom < 4
        ? 0
        : zoom < 5
        ? 1
        : zoom < 6
        ? 2
        : zoom < 8
        ? 3
        : 4;
    final ck = (p.data, p.camera.crs, p.compact, step);
    if (_contourKey != ck) {
      _paths = _contours();
      _contourKey = ck;
    }
    final visible = p._visibleStations(p.camera.nonRotatedSize);
    final limit = p._stationDrawLimit(),
        showText =
            !p.compact &&
            zoom >= 6.2 &&
            visible.length <= CencIrPainter._maxStationLabels;
    final chosen = visible.take(limit).toList();
    final hidden = visible.length - chosen.length;
    final epiPixel = p.camera.getOffsetFromOrigin(
      WorldWrap.latLngClosestToCamera(
        LatLng(p.data.epiLat, p.data.epiLon),
        p.camera,
      ),
    );
    final epiVisible = (Offset.zero & p.camera.nonRotatedSize)
        .inflate(100)
        .contains(epiPixel);
    final stByLevel = <int, List<InstrumentIntensity>>{};
    for (final st in chosen) {
      (stByLevel[p._csisLevel(st.intensity)] ??= []).add(st);
    }
    final textSets = <String, List<String>>{};
    String textKey(List<String> lines) =>
        'rq_cir_${dpr}_t_${lines.map((x) => '${x.length}:$x').join()}';
    if (showText) {
      for (final st in chosen) {
        final lines = _texts(st);
        if (lines.isNotEmpty) textSets[textKey(lines)] = lines;
      }
    }
    String sprite(String part) => 'rq_cir_${dpr}_$part';
    final epi = sprite('epi_${p.compact ? '' : p.data.locName}_${p.compact}');
    final revision = (
      ck,
      dpr,
      showText,
      epiVisible,
      chosen.map((s) => _index[s]).join(','),
    );
    final contourLevels = <int>{
      for (final row in _paths)
        ((row['properties'] as Map)['f'] ?? (row['properties'] as Map)['b'])
            as int,
    }.toList()..sort();
    List<Map<String, Object?>> features() {
      final rows = [..._paths];
      var order = 0;
      void marker(
        double lon,
        double lat,
        String image,
        String kind, {
        int len = 0,
      }) {
        final off = kind == 'text';
        rows.add(
          productFeature(
            'Point',
            [lon, lat],
            {
              'img': image,
              'kind': kind,
              'len': len,
              'sort': order++,
              'oa': [0, off ? 12 : 0],
              'ob': [0, off ? 14 : 0],
            },
          ),
        );
      }

      if (epiVisible) marker(p.data.epiLon, p.data.epiLat, epi, 'epi');
      for (final level in stByLevel.keys.toList()..sort()) {
        for (final st in stByLevel[level]!) {
          marker(st.longitude, st.latitude, sprite('disc_$level'), 'disc');
          marker(
            st.longitude,
            st.latitude,
            sprite('roman_$level'),
            'roman',
            len: p._csisRomanLabel(level).length,
          );
          if (showText) {
            final lines = _texts(st);
            if (lines.isNotEmpty) {
              marker(st.longitude, st.latitude, textKey(lines), 'text');
            }
          }
        }
      }
      return rows;
    }

    Object sizeAt(double r) => [
      'match',
      ['get', 'kind'],
      'disc',
      r / 10,
      'roman',
      [
        'match',
        ['get', 'len'],
        for (var len = 1; len <= 3; len++) ...[
          len,
          cencIrRomanFontSize(r, len) / 12,
        ],
        cencIrRomanFontSize(r, 4) / 12,
      ],
      1,
    ];
    final iconSize = ml.Expression<num>.raw([
      'interpolate',
      ['linear'],
      ['zoom'],
      for (final r in [8.0, 12 / 1.34, 6.4 / .7, 10.0]) ...[
        2.2 + (r - 8) * 1.9,
        sizeAt(r),
      ],
    ]);
    final slot = VectorBasemapGpuLayerSlot.cencIr;
    return Stack(
      children: [
        ProductGeoJsonGroup(
          key: ValueKey((p.data, contourLevels.join(','))),
          group: 'cencIr',
          slot: slot,
          revision: revision,
          features: features,
          sprites: () => {
            if (epiVisible) epi: () => _epicenter(dpr),
            for (final level in stByLevel.keys) ...{
              sprite('disc_$level'): () => _disc(level, dpr),
              sprite('roman_$level'): () => _roman(level, dpr),
            },
            for (final e in textSets.entries)
              e.key: () => _stationText(e.value, dpr),
          },
          layers: (src, id) => [
            for (final level in contourLevels) ...[
              ml.FillStyleLayer(
                id: '${id}_f$level',
                sourceId: src,
                filter: ml.Expression<bool>.raw([
                  '==',
                  ['get', 'f'],
                  level,
                ]),
                color: const ml.Expression<Color>.raw(['get', 'color']),
                antialias: const ml.Literal(false),
                opacity: const ml.Literal(.08),
              ),
              ml.LineStyleLayer(
                id: '${id}_b$level',
                sourceId: src,
                filter: ml.Expression<bool>.raw([
                  '==',
                  ['get', 'b'],
                  level,
                ]),
                color: const ml.Expression<Color>.raw(['get', 'color']),
                opacity: const ml.Literal(.45),
                width: const ml.Literal(1.2),
              ),
            ],
            ml.SymbolStyleLayer(
              id: '${id}_icons',
              sourceId: src,
              filter: const ml.Expression<bool>.raw(['has', 'img']),
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconSize: iconSize,
              iconOffset: const ml.Expression<Offset>.raw([
                'interpolate',
                ['linear'],
                ['zoom'],
                2.2,
                ['get', 'oa'],
                6,
                ['get', 'ob'],
              ]),
              sortKey: const ml.Expression<num>.raw(['get', 'sort']),
              zOrder: const ml.Literal(ml.SymbolZOrder.source),
              iconAllowOverlap: const ml.Literal(true),
              iconIgnorePlacement: const ml.Literal(true),
              iconRotationAlignment: const ml.Literal(
                ml.IconRotationAlignment.viewport,
              ),
              iconPitchAlignment: const ml.Literal(
                ml.IconPitchAlignment.viewport,
              ),
            ),
          ],
        ),
        if (!p.compact && hidden > 0 && zoom >= 5.5)
          IgnorePointer(
            child: CustomPaint(
              size: Size.infinite,
              painter: _CencOverflow(p, hidden),
            ),
          ),
      ],
    );
  }
}

/// Screen-fixed count is UI, not a geographic overlay.
class _CencOverflow extends CustomPainter {
  const _CencOverflow(this.p, this.hidden);
  final CencIrPainter p;
  final int hidden;
  @override
  void paint(Canvas c, Size s) => p._drawOverflowHint(c, s, hidden);
  @override
  bool shouldRepaint(_CencOverflow old) => old.hidden != hidden;
}
