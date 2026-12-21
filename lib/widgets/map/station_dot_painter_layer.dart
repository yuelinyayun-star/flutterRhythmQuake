import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../services/debug/map_drag_trace.dart';
import 'ka_kma_marker_style.dart';
import 'vector_basemap_gpu_overlays.dart';

class StationDot {
  final LatLng coordinate;
  final Color color;
  final double radius;
  final double fillOpacity;
  final double borderOpacity;
  final double borderWidth;

  const StationDot({
    required this.coordinate,
    required this.color,
    required this.radius,
    required this.fillOpacity,
    required this.borderOpacity,
    required this.borderWidth,
  });
}

// Wire layout: header (zoom sizing), then lon/lat/rgb/fill/border/radius/width.
// No feature/property Maps are allocated or passed across the sending isolate.
TransferableTypedData packNiedDisplayDots(List<StationDot> dots, bool zoom) {
  final wire = Float64List(1 + dots.length * 7);
  wire[0] = zoom ? 1 : 0;
  var i = 1;
  for (final d in dots) {
    final c = d.color;
    final rgb =
        (((c.r * 255).round().clamp(0, 255)) << 16) |
        (((c.g * 255).round().clamp(0, 255)) << 8) |
        ((c.b * 255).round().clamp(0, 255));
    wire[i++] = d.coordinate.longitude;
    wire[i++] = d.coordinate.latitude;
    wire[i++] = rgb.toDouble();
    wire[i++] = d.fillOpacity;
    wire[i++] = d.borderOpacity;
    wire[i++] = d.radius;
    wire[i++] = d.borderWidth;
  }
  return TransferableTypedData.fromList([wire]);
}

String encodeNiedDisplayDots(TransferableTypedData payload) =>
    MapDragTrace.measure('RQ/map.geoJsonSerialize.niedDotsWorker', () {
      final w = payload.materialize().asFloat64List();
      final features = <Map<String, Object?>>[];
      for (var i = 1; i < w.length; i += 7) {
        if (!w[i].isFinite || !w[i + 1].isFinite) continue;
        final bo = w[i + 4].clamp(0.0, 1.0);
        final stroke = bo > 0 && w[i + 6] > 0;
        features.add({
          'type': 'Feature',
          'geometry': {
            'type': 'Point',
            'coordinates': [w[i], w[i + 1]],
          },
          'properties': {
            'c': '#${w[i + 2].toInt().toRadixString(16).padLeft(6, '0')}',
            'fo': w[i + 3].clamp(0.0, 1.0),
            'bo': bo,
            if (w[0] == 0)
              'r': math.max(0.25, w[i + 5] - (stroke ? w[i + 6] * 0.5 : 0.0)),
            if (w[0] == 0) 'bw': stroke ? w[i + 6] : 0.0,
          },
        });
      }
      return jsonEncode({'type': 'FeatureCollection', 'features': features});
    });

({String text, TransferableTypedData utf8Bytes}) _encodeNiedWorkerFrame(
  TransferableTypedData packed,
) {
  final text = encodeNiedDisplayDots(packed);
  return (text: text, utf8Bytes: TransferableTypedData.fromList([utf8.encode(text)]));
}

/// Shares the exact existing point geometry and opacity encoding.
Map<String, Object?> stationDotsReferenceGeoJson(List<StationDot> dots, bool zoom) =>
    _StationDotPainterLayerState._buildStationDotsGeoJson(dots, zoom);

class StationDotPainterLayer extends StatefulWidget {
  final List<StationDot> dots;
  final bool sizeWithCameraZoom;
  final String? traceLabel;

  const StationDotPainterLayer({
    super.key,
    required this.dots,
    this.sizeWithCameraZoom = false,
    this.traceLabel,
  });

  @override
  State<StationDotPainterLayer> createState() => _StationDotPainterLayerState();
}

class _StationDotPainterLayerState extends State<StationDotPainterLayer> {
  static int _nextGpuGroupSeq = 0;

  // MapLibre GPU CircleStyleLayer state (active only inside GPU VectorBasemapLayer
  // when Z-order allows). Zero Dart pan/zoom overhead while committed.
  late final String _gpuGroupId = 'sdots_${++_nextGpuGroupSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  List<StationDot>? _gpuUploadedDots;
  bool? _gpuUploadedSizeWithZoom;
  bool _gpuCommitted = false;
  bool _gpuFailed = false;
  int _gpuSyncGeneration = 0;
  Future<void>? _niedWorkerSubmission;

  // Fallback Flutter Canvas projection caches (CPU no-GPU mode, online tiles,
  // radar/fault Z-order fallback, and tests).
  final _projected = <LatLng, Offset>{};
  List<Offset>? _projectedByIndex;
  final _z0Normalized = <LatLng, Offset>{};
  Float64List? _z0ByIndex;
  // World-space indices only: never cache the presented screen position.
  Rect? _candidateBounds;
  double? _candidateScale, _candidateRadius, _candidateWorld;
  final _candidateIndices = <int>[];
  List<StationDot>? _indexedDots;
  double? _zoom;
  Crs? _crs;
  _StationDotSpriteAtlas? _spriteAtlas;
  List<StationDot> get dots => widget.dots;
  bool get sizeWithCameraZoom => widget.sizeWithCameraZoom;

  static bool _isFlutterTestBinding() {
    final name = WidgetsBinding.instance.runtimeType.toString();
    return name.contains('TestWidgetsFlutterBinding') ||
        name.contains('AutomatedTestWidgetsFlutterBinding');
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuOverlayBinding();
  }

  @override
  void didUpdateWidget(covariant StationDotPainterLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.dots, dots)) {
      _candidateBounds = null;
      _candidateIndices.clear();
      _projectedByIndex = null;
      _z0ByIndex = null;
      _indexedDots = null;
      if (_projected.isNotEmpty || _z0Normalized.isNotEmpty) {
        final live = dots.map((dot) => dot.coordinate).toSet();
        _projected.removeWhere((coordinate, _) => !live.contains(coordinate));
        _z0Normalized.removeWhere(
          (coordinate, _) => !live.contains(coordinate),
        );
      }
    }
    _syncGpuOverlayBinding();
  }

  @override
  void dispose() {
    _gpuSyncGeneration++;
    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_gpuGroupId));
    }
    _spriteAtlas?.dispose();
    _spriteAtlas = null;
    super.dispose();
  }

  static bool _sameDots(
    List<StationDot>? prev,
    List<StationDot> next,
    bool sizeWithCameraZoom,
  ) {
    if (prev == null || prev.length != next.length) return false;
    if (identical(prev, next)) return true;
    for (var i = 0; i < next.length; i++) {
      final a = prev[i];
      final b = next[i];
      if (identical(a, b)) continue;
      if (a.coordinate != b.coordinate || a.color != b.color) {
        return false;
      }
      if (sizeWithCameraZoom) {
        // Ignore tiny zoom-induced overview opacity steps so zooming does not
        // re-upload thousands of station dots every 0.25 zoom increment, while
        // still detecting idle <-> active opacity transitions.
        if ((a.fillOpacity - b.fillOpacity).abs() > 0.04 ||
            (a.borderOpacity - b.borderOpacity).abs() > 0.08) {
          return false;
        }
      } else if (a.fillOpacity != b.fillOpacity ||
          a.borderOpacity != b.borderOpacity ||
          a.radius != b.radius ||
          a.borderWidth != b.borderWidth) {
        return false;
      }
    }
    return true;
  }

  void _syncGpuOverlayBinding() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller =
        gpuScope != null &&
            gpuScope.allowStationDots &&
            !gpuScope.controller.isDisposed
        ? gpuScope.controller
        : null;

    if (!identical(controller, _activeGpuController)) {
      final previous = _activeGpuController;
      _activeGpuController = controller;
      _gpuUploadedDots = null;
      _gpuUploadedSizeWithZoom = null;
      _gpuFailed = false;
      _gpuSyncGeneration++;
      if (_gpuCommitted) {
        _gpuCommitted = false;
      }
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuGroupId));
      }
    }

    if (controller == null) return;

    if (dots.isEmpty) {
      if (_gpuCommitted || _gpuUploadedDots != null) {
        _gpuUploadedDots = null;
        _gpuUploadedSizeWithZoom = null;
        _gpuCommitted = false;
        _gpuFailed = false;
        _gpuSyncGeneration++;
        unawaited(controller.removeGroup(_gpuGroupId));
      }
      return;
    }

    if (_gpuUploadedSizeWithZoom == sizeWithCameraZoom &&
        _sameDots(_gpuUploadedDots, dots, sizeWithCameraZoom)) {
      return;
    }

    if (_niedWorkerSubmission != null) return;
    final rebuildLayers =
        _gpuUploadedSizeWithZoom != null &&
        _gpuUploadedSizeWithZoom != sizeWithCameraZoom;
    final uploadDots = dots;
    final uploadZoomSized = sizeWithCameraZoom;
    _gpuUploadedDots = uploadDots;
    _gpuUploadedSizeWithZoom = uploadZoomSized;
    final generation = ++_gpuSyncGeneration;
    bool live() => mounted && generation == _gpuSyncGeneration &&
        identical(controller, _activeGpuController);
    void record(bool ok) {
      if (!live()) return;
      final failed = !ok;
      if (failed) _gpuUploadedDots = null;
      if (ok != _gpuCommitted || failed != _gpuFailed) {
        setState(() {
          _gpuCommitted = ok;
          _gpuFailed = failed;
        });
      }
    }
    if (widget.traceLabel == 'niedDots' && controller.usesFdsnWorkerBytes) {
      final packed = packNiedDisplayDots(uploadDots, uploadZoomSized);
      _niedWorkerSubmission = (() async {
        var ok = false;
        try {
          final frame = await compute(
            _encodeNiedWorkerFrame,
            packed,
            debugLabel: 'rq.nied.map-display',
          );
          if (!live()) return;
          ok = await controller.upsertWorkerEncodedGeoJsonGroup(
            groupId: _gpuGroupId,
            traceLabel: 'niedDots',
            slot: VectorBasemapGpuLayerSlot.stationDots,
            text: frame.text,
            bytes: frame.utf8Bytes.materialize().asUint8List(),
            rebuildLayers: rebuildLayers,
            buildLayers: (sourceId) => [_buildGpuCircleLayer(sourceId, uploadZoomSized)],
            isCurrent: live,
          );
          record(ok);
        } catch (e, st) {
          if (live()) {
            record(false);
            FlutterError.reportError(FlutterErrorDetails(
              exception: e, stack: st, library: 'NIED map display',
            ));
          }
        } finally {
          _niedWorkerSubmission = null;
          // One in-flight job; if input changed in the meantime, schedule the
          // latest. Do not retry a rejected copy endlessly or revert its backend.
          if (mounted &&
              (!identical(uploadDots, dots) ||
               uploadZoomSized != sizeWithCameraZoom ||
               !identical(controller, _activeGpuController))) {
            _syncGpuOverlayBinding();
          }
        }
      })();
      return;
    }
    final geoJson = _buildStationDotsGeoJson(uploadDots, uploadZoomSized);
    unawaited(controller.upsertGeoJsonGroup(
      groupId: _gpuGroupId,
      traceLabel: widget.traceLabel,
      slot: VectorBasemapGpuLayerSlot.stationDots,
      data: ml.GeoJsonData.json(geoJson),
      rebuildLayers: rebuildLayers,
      buildLayers: (sourceId) => [_buildGpuCircleLayer(sourceId, uploadZoomSized)],
    ).then(record));
  }

  static Map<String, Object?> _buildStationDotsGeoJson(
    List<StationDot> dots,
    bool sizeWithCameraZoom,
  ) {
    final features = <Map<String, Object?>>[];
    for (final dot in dots) {
      final lat = dot.coordinate.latitude;
      final lon = dot.coordinate.longitude;
      if (!lat.isFinite || !lon.isFinite) continue;
      final fillAlpha = dot.fillOpacity.clamp(0.0, 1.0);
      final borderAlpha = dot.borderOpacity.clamp(0.0, 1.0);
      final properties = <String, Object?>{
        'c': VectorBasemapGpuOverlayController.rgbHex(dot.color),
        'fo': fillAlpha,
        'bo': borderAlpha,
      };
      if (!sizeWithCameraZoom) {
        final hasStroke = borderAlpha > 0 && dot.borderWidth > 0;
        properties['r'] = math.max(
          0.25,
          dot.radius - (hasStroke ? dot.borderWidth * 0.5 : 0.0),
        );
        properties['bw'] = hasStroke ? dot.borderWidth : 0.0;
      }
      features.add({
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [lon, lat],
        },
        'properties': properties,
      });
    }
    return {'type': 'FeatureCollection', 'features': features};
  }

  ml.CircleStyleLayer _buildGpuCircleLayer(
    String sourceId,
    bool sizeWithCameraZoom,
  ) => buildStationDotCircleStyle(
    id: 'rq_lyr_$_gpuGroupId',
    sourceId: sourceId,
    sizeWithCameraZoom: sizeWithCameraZoom,
  );

  @override
  Widget build(BuildContext context) {
    if (dots.isEmpty) {
      _projected.clear();
      _projectedByIndex = null;
      _z0Normalized.clear();
      _z0ByIndex = null;
      _indexedDots = null;
      return const SizedBox.shrink();
    }
    // When MapLibre GPU CircleStyleLayer is active and healthy, skip
    // subscribing to MapCamera and skip all Dart projection/paint work so dots
    // never flash a lagging CPU fallback during pan & zoom.
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }

    final camera = MapCamera.of(context);
    final isEpsg3857 = camera.crs.runtimeType == Epsg3857;
    if (_crs != camera.crs) {
      _projected.clear();
      _projectedByIndex = null;
      _z0Normalized.clear();
      _z0ByIndex = null;
      _indexedDots = null;
      _candidateBounds = null;
      _candidateIndices.clear();
      _zoom = null;
      _crs = camera.crs;
    }

    final visible = camera.pixelBounds.inflate(12);
    final worldWidth = camera.getWorldWidthAtZoom();
    final zoomRadius = sizeWithCameraZoom
        ? KaKmaMarkerStyle.dotSizeForZoom(camera.zoom) / 2
        : null;
    // A hidden station changing color must not invalidate the whole map.
    // Keep the original observations; select only dots this camera can paint.
    final visibleDots = <({StationDot dot, Offset point})>[];

    if (isEpsg3857) {
      var z0ByIndex = _z0ByIndex;
      if (z0ByIndex == null ||
          !identical(_indexedDots, dots) ||
          z0ByIndex.length != dots.length * 2) {
        final coords = Float64List(dots.length * 2);
        for (var i = 0; i < dots.length; i++) {
          final coord = dots[i].coordinate;
          final norm = _z0Normalized.putIfAbsent(
            coord,
            () => camera.crs.latLngToOffset(coord, 0) / 256.0,
          );
          coords[i * 2] = norm.dx;
          coords[i * 2 + 1] = norm.dy;
        }
        _z0ByIndex = z0ByIndex = coords;
        _indexedDots = dots;
        if (_z0Normalized.length > dots.length) {
          final live = dots.map((dot) => dot.coordinate).toSet();
          _z0Normalized.removeWhere(
            (coordinate, _) => !live.contains(coordinate),
          );
        }
      }
      final scale = camera.crs.scale(camera.zoom);
      final cached = _candidateBounds;
      final buffered = dots.length >= 128;
      final reuse =
          buffered &&
          cached != null &&
          _candidateScale == scale &&
          _candidateWorld == worldWidth &&
          _candidateRadius == zoomRadius &&
          cached.contains(visible.topLeft) &&
          cached.contains(visible.bottomRight);
      final rebuild = buffered && !reuse;
      if (rebuild) {
        _candidateBounds = visible.inflate(
          math.min(visible.width, visible.height) * 0.35,
        );
        _candidateScale = scale;
        _candidateWorld = worldWidth;
        _candidateRadius = zoomRadius;
        _candidateIndices.clear();
      }
      final count = reuse ? _candidateIndices.length : dots.length;
      for (var n = 0; n < count; n++) {
        final i = reuse ? _candidateIndices[n] : n;
        final px = z0ByIndex[i * 2] * scale;
        final py = z0ByIndex[i * 2 + 1] * scale;
        final dot = dots[i];
        final radius = zoomRadius ?? dot.radius;
        if (rebuild) {
          if (!_intersectsWorld(
            px,
            py,
            radius,
            _candidateBounds!,
            worldWidth,
          )) {
            continue;
          }
          _candidateIndices.add(i);
        }
        if (_intersectsWorld(px, py, radius, visible, worldWidth)) {
          visibleDots.add((dot: dot, point: Offset(px, py)));
        }
      }
    } else {
      if (_zoom != camera.zoom) {
        _projected.clear();
        _projectedByIndex = null;
        _indexedDots = null;
        _zoom = camera.zoom;
      }
      var projectedByIndex = _projectedByIndex;
      if (projectedByIndex == null ||
          !identical(_indexedDots, dots) ||
          projectedByIndex.length != dots.length) {
        projectedByIndex = List<Offset>.generate(dots.length, (i) {
          final coord = dots[i].coordinate;
          return _projected.putIfAbsent(
            coord,
            () => camera.projectAtZoom(coord),
          );
        }, growable: false);
        _projectedByIndex = projectedByIndex;
        _indexedDots = dots;
        if (_projected.length > dots.length) {
          final live = dots.map((dot) => dot.coordinate).toSet();
          _projected.removeWhere((coordinate, _) => !live.contains(coordinate));
        }
      }
      for (var i = 0; i < dots.length; i++) {
        final dot = dots[i];
        final projected = projectedByIndex[i];
        final radius = zoomRadius ?? dot.radius;
        bool intersects(double shift) =>
            _intersects(projected.dx + shift, projected.dy, radius, visible);
        if (intersects(0) ||
            (worldWidth != 0 &&
                (intersects(-worldWidth) || intersects(worldWidth)))) {
          visibleDots.add((dot: dot, point: projected));
        }
      }
    }

    if (visibleDots.isEmpty) return const SizedBox.shrink();
    final useAtlas = !_isFlutterTestBinding();
    final atlas = useAtlas ? (_spriteAtlas ??= _StationDotSpriteAtlas()) : null;
    final dpr = useAtlas
        ? MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0)
        : 1.0;
    return MobileLayerTransformer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: camera.size,
          isComplex: true,
          willChange: false,
          painter: _StationDotPainter(
            camera: camera,
            dots: visibleDots,
            sizeWithCameraZoom: sizeWithCameraZoom,
            atlas: atlas,
            devicePixelRatio: dpr,
          ),
        ),
      ),
    );
  }
}

ml.CircleStyleLayer buildStationDotCircleStyle({
  required String id,
  required String sourceId,
  required bool sizeWithCameraZoom,
  bool residentPaint = false,
}) {
  // Matches KaKmaMarkerStyle.dotSizeForZoom(fmZoom) / 2 minus half of
  // borderWidthForZoom(fmZoom) (MapLibre draws strokes outside circle-radius,
  // while Canvas centers strokes on radius), with mlZoom = fmZoom - 1.
  // Continues growing smoothly past fmZoom 10 (mlZoom 9) up to 11.5dp at
  // fmZoom 14 (mlZoom 13) so zoomed-in station dots remain clear on mobile.
  final radiusExpr = sizeWithCameraZoom
      ? const ml.Expression<num>.raw([
          'interpolate',
          ['linear'],
          ['zoom'],
          2.0,
          0.275,
          2.2,
          0.37,
          6.0,
          1.90,
          8.947368421052632,
          3.30,
          13.0,
          5.20,
        ])
      : const ml.Expression<num>.raw(['get', 'r']);
  final strokeWidthExpr = sizeWithCameraZoom
      ? const ml.Expression<num>.raw([
          'interpolate',
          ['linear'],
          ['zoom'],
          2.2,
          0.35,
          6.0,
          0.90,
          13.0,
          1.10,
        ])
      : const ml.Expression<num>.raw(['get', 'bw']);

  final color = residentPaint
      ? const ml.Expression<Color>.raw([
          'to-color',
          [
            'coalesce',
            ['feature-state', 'c'],
            ['get', 'c'],
          ],
        ])
      : const ml.Expression<Color>.raw(['get', 'c']);
  ml.Expression<num> opacity(String name) => ml.Expression<num>.raw(
    residentPaint
        ? [
            'number',
            [
              'coalesce',
              ['feature-state', name],
              ['get', name],
            ],
            0,
          ]
        : ['get', name],
  );
  return ml.CircleStyleLayer(
    id: id,
    sourceId: sourceId,
    color: color,
    opacity: opacity('fo'),
    strokeColor: color,
    strokeOpacity: opacity('bo'),
    radius: radiusExpr,
    strokeWidth: strokeWidthExpr,
    blur: const ml.Literal(0),
    pitchAlignment: const ml.Literal(ml.CirclePitchAlignment.viewport),
    pitchScale: const ml.Literal(ml.CirclePitchScale.viewport),
  );
}

bool _intersectsWorld(
  double x,
  double y,
  double radius,
  Rect bounds,
  double world,
) =>
    _intersects(x, y, radius, bounds) ||
    (world != 0 &&
        (_intersects(x - world, y, radius, bounds) ||
            _intersects(x + world, y, radius, bounds)));

class _StationDotPainter extends CustomPainter {
  final MapCamera camera;
  final List<({StationDot dot, Offset point})> dots;
  final bool sizeWithCameraZoom;
  final _StationDotSpriteAtlas? atlas;
  final double devicePixelRatio;

  _StationDotPainter({
    required this.camera,
    required this.dots,
    required this.sizeWithCameraZoom,
    this.atlas,
    this.devicePixelRatio = 1.0,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final worldWidth = camera.getWorldWidthAtZoom();
    final origin = camera.pixelOrigin;
    final visible = camera.pixelBounds.inflate(12);
    final zoomRadius = sizeWithCameraZoom
        ? KaKmaMarkerStyle.dotSizeForZoom(camera.zoom) / 2
        : null;
    final zoomBorder = sizeWithCameraZoom
        ? KaKmaMarkerStyle.borderWidthForZoom(camera.zoom)
        : null;

    final spriteAtlas = atlas;
    if (spriteAtlas != null &&
        spriteAtlas.draw(
          canvas: canvas,
          dots: dots,
          origin: origin,
          visible: visible,
          worldWidth: worldWidth,
          zoomRadius: zoomRadius,
          zoomBorder: zoomBorder,
          devicePixelRatio: devicePixelRatio,
        )) {
      return;
    }

    // Most stations share a few styles. Keep the same individual circle order,
    // without repeatedly sending identical colors and widths through dart:ui.
    // This palette lives for this paint only, so it cannot grow across frames.
    final styles = <(Color, double, double, double), _DotPaints>{};

    for (final projectedDot in dots) {
      final dot = projectedDot.dot;
      final radius = zoomRadius ?? dot.radius;
      final borderWidth = zoomBorder ?? dot.borderWidth;
      final projected = projectedDot.point;
      final fillAlpha = dot.fillOpacity.clamp(0.0, 1.0);
      final borderAlpha = dot.borderOpacity.clamp(0.0, 1.0);
      final style = styles.putIfAbsent((
        dot.color,
        fillAlpha,
        borderAlpha,
        borderWidth,
      ), () => _DotPaints(dot.color, fillAlpha, borderAlpha, borderWidth));
      _drawAt(canvas, projected, origin, visible, style, radius);
      if (worldWidth == 0) continue;

      for (double shift = -worldWidth; ; shift -= worldWidth) {
        final x = projected.dx + shift;
        if (!_intersects(x, projected.dy, radius, visible)) break;
        final shifted = Offset(x, projected.dy);
        _drawAt(canvas, shifted, origin, visible, style, radius);
      }
      for (double shift = worldWidth; ; shift += worldWidth) {
        final x = projected.dx + shift;
        if (!_intersects(x, projected.dy, radius, visible)) break;
        final shifted = Offset(x, projected.dy);
        _drawAt(canvas, shifted, origin, visible, style, radius);
      }
    }
  }

  void _drawAt(
    Canvas canvas,
    Offset projected,
    Offset origin,
    Rect visible,
    _DotPaints style,
    double radius,
  ) {
    if (!_isVisible(projected, visible, radius)) return;
    final local = projected - origin;
    if (style.fill case final fill?) {
      canvas.drawCircle(local, radius, fill);
    }
    if (style.stroke case final stroke?) {
      canvas.drawCircle(local, radius, stroke);
    }
  }

  bool _isVisible(Offset projected, Rect visible, double radius) {
    return _intersects(projected.dx, projected.dy, radius, visible);
  }

  @override
  bool shouldRepaint(covariant _StationDotPainter oldDelegate) {
    if (oldDelegate.camera != camera ||
        oldDelegate.sizeWithCameraZoom != sizeWithCameraZoom ||
        oldDelegate.dots.length != dots.length) {
      return true;
    }
    if (identical(oldDelegate.dots, dots)) return false;
    for (var index = 0; index < dots.length; index++) {
      final previous = oldDelegate.dots[index].dot;
      final current = dots[index].dot;
      if (previous.coordinate != current.coordinate ||
          previous.color != current.color ||
          previous.radius != current.radius ||
          previous.fillOpacity != current.fillOpacity ||
          previous.borderOpacity != current.borderOpacity ||
          previous.borderWidth != current.borderWidth) {
        return true;
      }
    }
    return false;
  }
}

class _DotPaints {
  _DotPaints(Color color, double fillAlpha, double borderAlpha, double width)
    : fill = fillAlpha > 0
          ? (Paint()
              ..style = PaintingStyle.fill
              ..color = color.withValues(alpha: fillAlpha))
          : null,
      stroke = borderAlpha > 0 && width > 0
          ? (Paint()
              ..style = PaintingStyle.stroke
              ..color = color.withValues(alpha: borderAlpha)
              ..strokeWidth = width)
          : null;
  final Paint? fill, stroke;
}

bool _intersects(double x, double y, double radius, Rect visible) =>
    x + radius > visible.left &&
    x - radius < visible.right &&
    y + radius > visible.top &&
    y - radius < visible.bottom;

typedef _DotSpriteKey = (
  int colorRgb,
  int fillQ,
  int borderQ,
  int radiusQ,
  int borderWQ,
);

class _DotSpriteSlot {
  const _DotSpriteSlot({
    required this.color,
    required this.fillAlpha,
    required this.borderAlpha,
    required this.radius,
    required this.borderWidth,
    required this.srcLeft,
    required this.srcTop,
    required this.srcSize,
    required this.anchorPx,
  });

  final Color color;
  final double fillAlpha;
  final double borderAlpha;
  final double radius;
  final double borderWidth;
  final double srcLeft;
  final double srcTop;
  final double srcSize;
  final double anchorPx;
}

/// Batches station circles into a single `canvas.drawRawAtlas` GPU call when
/// `StationDotPainterLayer` runs on the Flutter Canvas fallback path (no-GPU
/// CPU mode, online raster tile basemaps, or Flutter weather overlay Z-order).
class _StationDotSpriteAtlas {
  static const int _maxSlots = 256;
  static const int _columns = 16;
  static final Paint _atlasPaint = Paint()..filterQuality = FilterQuality.low;

  ui.Image? _image;
  double _bakedDpr = 0;
  final Map<_DotSpriteKey, _DotSpriteSlot> _slots = {};
  final List<_DotSpriteKey> _slotOrder = [];
  Float32List _transforms = Float32List(0);
  Float32List _rects = Float32List(0);

  void dispose() {
    _image?.dispose();
    _image = null;
    _slots.clear();
    _slotOrder.clear();
    _bakedDpr = 0;
  }

  static _DotSpriteKey _keyFor(
    Color color,
    double fillAlpha,
    double borderAlpha,
    double radius,
    double borderWidth,
  ) {
    final rgb = color.toARGB32() & 0x00FFFFFF;
    final fillQ = (fillAlpha * 255.0).round().clamp(0, 255);
    final borderQ = (borderAlpha * 255.0).round().clamp(0, 255);
    final radiusQ = (radius * 2.0).round().clamp(1, 64);
    final borderWQ = (borderWidth * 4.0).round().clamp(0, 32);
    return (rgb, fillQ, borderQ, radiusQ, borderWQ);
  }

  bool draw({
    required Canvas canvas,
    required List<({StationDot dot, Offset point})> dots,
    required Offset origin,
    required Rect visible,
    required double worldWidth,
    required double? zoomRadius,
    required double? zoomBorder,
    required double devicePixelRatio,
  }) {
    final quantDpr = (devicePixelRatio * 2).round() / 2;
    var needsRebuild = _image == null || _bakedDpr != quantDpr;

    if (_bakedDpr != quantDpr) {
      _slots.clear();
      _slotOrder.clear();
    }

    // Register any unseen styles before packing.
    for (final item in dots) {
      final dot = item.dot;
      final radius = zoomRadius ?? dot.radius;
      final borderWidth = zoomBorder ?? dot.borderWidth;
      final fillAlpha = dot.fillOpacity.clamp(0.0, 1.0);
      final borderAlpha = dot.borderOpacity.clamp(0.0, 1.0);
      final key = _keyFor(
        dot.color,
        fillAlpha,
        borderAlpha,
        radius,
        borderWidth,
      );
      if (!_slots.containsKey(key)) {
        if (_slotOrder.length >= _maxSlots) {
          // Reset cache cleanly if styles ever exceed the bounded atlas budget.
          _slots.clear();
          _slotOrder.clear();
        }
        _slotOrder.add(key);
        _slots[key] = _DotSpriteSlot(
          color: dot.color,
          fillAlpha: key.$2 / 255.0,
          borderAlpha: key.$3 / 255.0,
          radius: key.$4 / 2.0,
          borderWidth: key.$5 / 4.0,
          srcLeft: 0,
          srcTop: 0,
          srcSize: 0,
          anchorPx: 0,
        );
        needsRebuild = true;
      }
    }

    if (needsRebuild) {
      if (!_rebuildAtlas(quantDpr)) return false;
    }

    final image = _image;
    if (image == null) return false;

    final invDpr = 1.0 / _bakedDpr;
    var count = 0;

    void emit(Offset projected, _DotSpriteSlot slot, double actualRadius) {
      if (!_intersects(projected.dx, projected.dy, actualRadius, visible)) {
        return;
      }
      final base = count * 4;
      if (base + 4 > _transforms.length) {
        final nextCap = math.max(256, (_transforms.length * 2));
        final nextT = Float32List(nextCap)
          ..setRange(0, _transforms.length, _transforms);
        final nextR = Float32List(nextCap)..setRange(0, _rects.length, _rects);
        _transforms = nextT;
        _rects = nextR;
      }
      final scos = (actualRadius / slot.radius) * invDpr;
      final lx = projected.dx - origin.dx;
      final ly = projected.dy - origin.dy;
      _transforms[base] = scos;
      _transforms[base + 1] = 0.0;
      _transforms[base + 2] = lx - scos * slot.anchorPx;
      _transforms[base + 3] = ly - scos * slot.anchorPx;

      _rects[base] = slot.srcLeft;
      _rects[base + 1] = slot.srcTop;
      _rects[base + 2] = slot.srcLeft + slot.srcSize;
      _rects[base + 3] = slot.srcTop + slot.srcSize;
      count++;
    }

    for (final item in dots) {
      final dot = item.dot;
      final radius = zoomRadius ?? dot.radius;
      final borderWidth = zoomBorder ?? dot.borderWidth;
      final fillAlpha = dot.fillOpacity.clamp(0.0, 1.0);
      final borderAlpha = dot.borderOpacity.clamp(0.0, 1.0);
      final key = _keyFor(
        dot.color,
        fillAlpha,
        borderAlpha,
        radius,
        borderWidth,
      );
      final slot = _slots[key];
      if (slot == null) continue;
      final projected = item.point;
      emit(projected, slot, radius);
      if (worldWidth == 0) continue;
      for (double shift = -worldWidth; ; shift -= worldWidth) {
        final x = projected.dx + shift;
        if (!_intersects(x, projected.dy, radius, visible)) break;
        emit(Offset(x, projected.dy), slot, radius);
      }
      for (double shift = worldWidth; ; shift += worldWidth) {
        final x = projected.dx + shift;
        if (!_intersects(x, projected.dy, radius, visible)) break;
        emit(Offset(x, projected.dy), slot, radius);
      }
    }

    if (count == 0) return true;
    canvas.drawRawAtlas(
      image,
      Float32List.sublistView(_transforms, 0, count * 4),
      Float32List.sublistView(_rects, 0, count * 4),
      null,
      null,
      null,
      _atlasPaint,
    );
    return true;
  }

  bool _rebuildAtlas(double dpr) {
    if (_slotOrder.isEmpty) return false;
    var maxLogicalDiameter = 8.0;
    for (final key in _slotOrder) {
      final slot = _slots[key]!;
      final d = (slot.radius + slot.borderWidth * 0.5 + 2.0) * 2.0;
      if (d > maxLogicalDiameter) maxLogicalDiameter = d;
    }
    final cellPx = (maxLogicalDiameter * dpr).ceil().clamp(16, 128);
    final cols = math.min(_columns, _slotOrder.length);
    final rows = (_slotOrder.length + cols - 1) ~/ cols;
    final width = cols * cellPx;
    final height = rows * cellPx;
    if (width > 4096 || height > 4096) return false;

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final halfCell = cellPx * 0.5;
    final logicalHalf = halfCell / dpr;

    for (var i = 0; i < _slotOrder.length; i++) {
      final key = _slotOrder[i];
      final old = _slots[key]!;
      final col = i % cols;
      final row = i ~/ cols;
      final left = (col * cellPx).toDouble();
      final top = (row * cellPx).toDouble();
      final paints = _DotPaints(
        old.color,
        old.fillAlpha,
        old.borderAlpha,
        old.borderWidth,
      );
      canvas.save();
      canvas.translate(left, top);
      canvas.scale(dpr, dpr);
      final center = Offset(logicalHalf, logicalHalf);
      if (paints.fill case final fill?) {
        canvas.drawCircle(center, old.radius, fill);
      }
      if (paints.stroke case final stroke?) {
        canvas.drawCircle(center, old.radius, stroke);
      }
      canvas.restore();

      _slots[key] = _DotSpriteSlot(
        color: old.color,
        fillAlpha: old.fillAlpha,
        borderAlpha: old.borderAlpha,
        radius: old.radius,
        borderWidth: old.borderWidth,
        srcLeft: left,
        srcTop: top,
        srcSize: cellPx.toDouble(),
        anchorPx: halfCell,
      );
    }

    final picture = recorder.endRecording();
    try {
      final nextImage = picture.toImageSync(width, height);
      _image?.dispose();
      _image = nextImage;
      _bakedDpr = dpr;
      return true;
    } finally {
      picture.dispose();
    }
  }
}
