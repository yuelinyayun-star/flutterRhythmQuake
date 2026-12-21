import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:maplibre/maplibre.dart' as ml;

import '../../core/seedlink_station_style.dart';
import '../../core/fdsn_intensity.dart';
import '../../core/intensity_calculator.dart';
import '../../services/sources/fdsn_station_service.dart';
import 'vector_basemap_gpu_overlays.dart';
import 'fdsn_display_encoder.dart';
import '../../services/debug/map_drag_trace.dart';

class FdsnStationLayer extends StatefulWidget {
  final List<FdsnStation> stations;
  @visibleForTesting
  final FdsnLayerDiagnostics? diagnostics;
  const FdsnStationLayer({super.key, required this.stations, this.diagnostics});
  @override
  State<FdsnStationLayer> createState() => _FdsnStationLayerState();
}

@visibleForTesting
class FdsnLayerDiagnostics {
  int projections = 0;
  int paints = 0;
  int pictureRecordings = 0;
  int recordedStations = 0;
  int atlasBuilds = 0;
  int atlasDraws = 0;
  int preparationMicros = 0;
  int glyphCreations = 0;
  int selectionVisits = 0;
  int spatialIndexBuilds = 0;
  int bufferAllocations = 0;
  int atlasSlots = 0;
  int eventPaints = 0;
  int Function()? displayNowMicros;
  Future<FdsnEncodedFrame> Function(FdsnDisplayRows, List<String>)?
  displayEncoder;
  int sampledDisplayFrames = 0;
}

class _FdsnStationLayerState extends State<FdsnStationLayer> {
  static int _nextGpuGroupSeq = 0;
  static const int _maxGpuLabelSprites = 512;

  late final String _gpuGroupId = 'fdsn_${++_nextGpuGroupSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  List<_StationGlyph>? _gpuUploadedGlyphs;
  bool _gpuCommitted = false;
  bool _gpuHasEvents = false;
  bool _gpuEventBlinkOn = true;
  int _gpuSyncGeneration = 0;
  int _gpuLabelSpriteCount = 0;
  Timer? _gpuEventTimer;
  // Rate limit only what the Android native map samples; never upstream.
  static const _intervalUs = 250000;
  final _displayClock = Stopwatch()..start();
  int get _displayUs =>
      widget.diagnostics?.displayNowMicros?.call() ??
      _displayClock.elapsedMicroseconds;
  int _lastSampleUs = -_intervalUs, _lastPrepUs = -_intervalUs;
  Timer? _displayWake;
  bool _packedBusy = false;
  final _encoder = FdsnDisplayEncoder();

  bool _sampleDue([int? after]) {
    final wait = _intervalUs - (_displayUs - (after ?? _lastSampleUs));
    if (wait <= 0) return true;
    _displayWake ??= Timer(Duration(microseconds: wait), () {
      _displayWake = null;
      if (mounted) setState(() {});
    });
    return false;
  }

  List<_StationGlyph> _glyphs = const [];
  List<_StationGlyph> _inputGlyphs = const [];
  List<FdsnStation> _preparedStations = const [];
  List<_StationGlyph?> _preparedGlyphs = const [];
  final _scene = _FdsnScene();
  bool _dirty = true;
  Crs? _crs;
  FdsnIntensityScale? _preparedScale;
  Timer? _expiry;
  int? _nextMotionExpiryUs;
  AppLifecycleListener? _lifecycle;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _lifecycle = AppLifecycleListener(onShow: _scheduleMotionExpiry);
    }
    SeedLinkStationStyle.shape.addListener(_scaleChanged);
    FdsnIntensity.scale.addListener(_scaleChanged);
  }

  void _scaleChanged() => setState(() => _dirty = true);

  void _scheduleMotionExpiry() {
    _expiry?.cancel();
    _expiry = null;
    final deadline = _nextMotionExpiryUs;
    if (deadline == null) return;
    final remaining = deadline - DateTime.now().microsecondsSinceEpoch;
    if (remaining <= 0) {
      _scaleChanged();
    } else {
      _expiry = Timer(Duration(microseconds: remaining + 1000), _scaleChanged);
    }
  }

  @override
  void didUpdateWidget(FdsnStationLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.stations, widget.stations)) _dirty = true;
  }

  void _prepare(Crs crs) {
    final watch = widget.diagnostics == null ? null : (Stopwatch()..start());
    _dirty = false;
    final sameCrs = _crs == crs;
    _crs = crs;
    final now = DateTime.now().microsecondsSinceEpoch;
    int? expires;
    final mode = SeedLinkStationStyle.shape.value;
    final scale = FdsnIntensity.scale.value;
    final glyphs = <_StationGlyph>[];
    final prepared = List<_StationGlyph?>.filled(widget.stations.length, null);
    Map<(String, String), (FdsnStation, _StationGlyph)>? previousByCode;
    for (var i = 0; i < widget.stations.length; i++) {
      final station = widget.stations[i];
      final shape = SeedLinkStationStyle.resolve(mode, station.sensorType);
      final updated = station.lastMotionUpdate;
      if (updated == null || updated.microsecondsSinceEpoch > now) continue;
      final end =
          updated.microsecondsSinceEpoch +
          FdsnStation.motionRetention.inMicroseconds;
      if (end <= now) continue;
      if (expires == null || end < expires) expires = end;
      var previous = i < _preparedStations.length ? _preparedStations[i] : null;
      var oldGlyph = i < _preparedGlyphs.length ? _preparedGlyphs[i] : null;
      if (previous?.network != station.network ||
          previous?.station != station.station) {
        previousByCode ??= {
          for (var n = 0; n < _preparedStations.length; n++)
            if (_preparedGlyphs[n] != null)
              (_preparedStations[n].network, _preparedStations[n].station): (
                _preparedStations[n],
                _preparedGlyphs[n]!,
              ),
        };
        final match = previousByCode[(station.network, station.station)];
        previous = match?.$1;
        oldGlyph = match?.$2;
      }
      final sameCoordinate =
          sameCrs && previous?.coordinate == station.coordinate;
      if (oldGlyph != null &&
          oldGlyph.shape == shape &&
          sameCoordinate &&
          _preparedScale == scale &&
          switch (scale) {
            FdsnIntensityScale.mmi => previous?.intensity == station.intensity,
            FdsnIntensityScale.csis =>
              previous?.pga == station.pga && previous?.pgv == station.pgv,
            FdsnIntensityScale.gq => previous?.activity == station.activity,
          }) {
        prepared[i] = oldGlyph;
        glyphs.add(oldGlyph);
        continue;
      }
      final raw = station.activity?.ratio;
      final ratio = raw != null && raw.isFinite && raw >= 0 ? raw : null;
      final intensity = FdsnIntensity.displayLevel(
        scale,
        mmi: station.intensity,
        pgaGal: station.pga,
        pgvCms: station.pgv,
      );
      final isRatio = scale == FdsnIntensityScale.gq;
      final level = isRatio
          ? (ratio == null ? -1 : SeedLinkStationStyle.colorIndex(ratio))
          : (intensity ?? -1);
      final color = isRatio
          ? SeedLinkStationStyle.ratioColor(ratio)
          : intensity == null
          ? 0xFF2F80ED
          : scale == FdsnIntensityScale.csis
          ? IntensityCalculator.getCsisColor(intensity)
          : _mmiColors[intensity - 1];
      final label = isRatio
          ? (ratio?.toStringAsFixed(1) ?? '-.-')
          : (intensity?.toString() ?? '');
      final eventColor =
          isRatio && ratio != null && station.activity?.event == true
          ? SeedLinkStationStyle.eventColor(ratio)
          : null;
      if (oldGlyph != null &&
          oldGlyph.shape == shape &&
          sameCoordinate &&
          oldGlyph.level == level &&
          oldGlyph.color == color &&
          oldGlyph.label == label &&
          oldGlyph.eventColor == eventColor) {
        prepared[i] = oldGlyph;
        glyphs.add(oldGlyph);
        continue;
      }
      final Offset point;
      if (oldGlyph != null && sameCoordinate) {
        point = oldGlyph.point;
      } else {
        widget.diagnostics?.projections++;
        point = crs.latLngToOffset(station.coordinate, 0);
      }
      final glyph = _StationGlyph(
        station.coordinate,
        point,
        color,
        label,
        level,
        shape,
        eventColor,
      );
      widget.diagnostics?.glyphCreations++;
      prepared[i] = glyph;
      glyphs.add(glyph);
    }
    _preparedStations = widget.stations;
    _preparedGlyphs = prepared;
    _preparedScale = scale;
    // New sample timestamps must refresh expiry without invalidating unchanged pixels.
    var sameVisuals = glyphs.length == _inputGlyphs.length;
    if (sameVisuals) {
      for (var i = 0; i < glyphs.length; i++) {
        final a = glyphs[i], b = _inputGlyphs[i];
        if (!identical(a, b) &&
            (a.coordinate != b.coordinate ||
                a.level != b.level ||
                a.point != b.point ||
                a.color != b.color ||
                a.label != b.label ||
                a.shape != b.shape ||
                a.eventColor != b.eventColor)) {
          sameVisuals = false;
          break;
        }
      }
    }
    if (!sameVisuals) {
      _inputGlyphs = glyphs;
      _glyphs = glyphs;
      if (_glyphs.isEmpty) _scene.clear();
    }
    _nextMotionExpiryUs = expires;
    _expiry?.cancel();
    _expiry = expires == null
        ? null
        : Timer(Duration(microseconds: expires - now + 1000), _scaleChanged);
    widget.diagnostics?.preparationMicros += watch!.elapsedMicroseconds;
  }

  void _syncGpuEventBlinkTimer() {
    if (!_gpuHasEvents || !_gpuCommitted || _activeGpuController == null) {
      _gpuEventTimer?.cancel();
      _gpuEventTimer = null;
      return;
    }
    if (_gpuEventTimer != null) return;
    void tick() {
      if (!mounted || !_gpuHasEvents || _activeGpuController == null) {
        _gpuEventTimer?.cancel();
        _gpuEventTimer = null;
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      final on = (now ~/ 500).isEven;
      if (on != _gpuEventBlinkOn) {
        _gpuEventBlinkOn = on;
        final controller = _activeGpuController;
        if (controller != null && !controller.isDisposed) {
          unawaited(
            controller.updateExistingLayersOnly(_gpuGroupId, (layers) {
              for (final layer in layers) {
                if (layer is ml.SymbolStyleLayer &&
                    layer.id == 'rq_lyr_${_gpuGroupId}_events') {
                  layer.iconOpacity = ml.Literal(on ? 1.0 : 0.0);
                }
              }
            }),
          );
        }
      }
      _gpuEventTimer = Timer(Duration(milliseconds: 500 - now % 500), tick);
    }

    tick();
  }

  static Future<ui.Image> _buildAnalyticalSdfImage({
    required double cell,
    required double ratio,
    required double spread,
    required double Function(double dx, double dy) signedDistance,
  }) {
    final px = (cell * ratio).ceil();
    final half = cell / 2.0;
    final bytes = Uint8List(px * px * 4);
    for (var y = 0; y < px; y++) {
      final dy = (y + 0.5) / ratio - half;
      for (var x = 0; x < px; x++) {
        final dx = (x + 0.5) / ratio - half;
        final d = signedDistance(dx, dy);
        // MapLibre SDF convention: alpha 192 (0.75) is the exact contour (d=0),
        // >192 is inside (d<0), <192 is outside (d>0).
        final alpha = (255.0 * (0.75 - d / spread)).round().clamp(0, 255);
        final o = (y * px + x) * 4;
        bytes[o] = alpha;
        bytes[o + 1] = alpha;
        bytes[o + 2] = alpha;
        bytes[o + 3] = alpha;
      }
    }
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      bytes,
      px,
      px,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  }

  static double _sdSegment(
    double px,
    double py,
    double ax,
    double ay,
    double bx,
    double by,
  ) {
    final pax = px - ax;
    final pay = py - ay;
    final bax = bx - ax;
    final bay = by - ay;
    final denom = bax * bax + bay * bay;
    final h = denom <= 0
        ? 0.0
        : ((pax * bax + pay * bay) / denom).clamp(0.0, 1.0);
    final dx = pax - bax * h;
    final dy = pay - bay * h;
    return math.sqrt(dx * dx + dy * dy);
  }

  static double _sdTriangle(
    double px,
    double py,
    double ax,
    double ay,
    double bx,
    double by,
    double cx,
    double cy,
  ) {
    final d0 = _sdSegment(px, py, ax, ay, bx, by);
    final d1 = _sdSegment(px, py, bx, by, cx, cy);
    final d2 = _sdSegment(px, py, cx, cy, ax, ay);
    final dist = math.min(d0, math.min(d1, d2));
    final c0 = (bx - ax) * (py - ay) - (by - ay) * (px - ax);
    final c1 = (cx - bx) * (py - by) - (cy - by) * (px - bx);
    final c2 = (ax - cx) * (py - cy) - (ay - cy) * (px - cx);
    final inside =
        (c0 >= 0 && c1 >= 0 && c2 >= 0) || (c0 <= 0 && c1 <= 0 && c2 <= 0);
    return inside ? -dist : dist;
  }

  static Future<({ui.Image image, double pixelRatio, bool sdf})>
  _buildShapeSprite(SeedLinkMarkerShape shape) async {
    const ratio = 3.0;
    const cell = 28.0;
    const spread = 4.0;
    const radius = 7.0;
    final image = await _buildAnalyticalSdfImage(
      cell: cell,
      ratio: ratio,
      spread: spread,
      signedDistance: (dx, dy) {
        switch (shape) {
          case SeedLinkMarkerShape.circle:
            return math.sqrt(dx * dx + dy * dy) - radius;
          case SeedLinkMarkerShape.square:
            final halfSide = radius * 1.41 * math.sqrt2 / 2.0;
            final qx = dx.abs() - halfSide;
            final qy = dy.abs() - halfSide;
            final outside = math.sqrt(
              math.max(qx, 0.0) * math.max(qx, 0.0) +
                  math.max(qy, 0.0) * math.max(qy, 0.0),
            );
            final inside = math.min(math.max(qx, qy), 0.0);
            return outside + inside;
          case SeedLinkMarkerShape.triangle:
          case SeedLinkMarkerShape.invertedTriangle:
            final dir = shape == SeedLinkMarkerShape.triangle ? 1.0 : -1.0;
            const extent = radius * 1.41;
            final x = extent * math.sqrt(3) / 2.0;
            return _sdTriangle(
              dx,
              dy,
              0.0,
              -extent * dir,
              x,
              extent * 0.5 * dir,
              -x,
              extent * 0.5 * dir,
            );
        }
      },
    );
    return (image: image, pixelRatio: ratio, sdf: true);
  }

  static Future<({ui.Image image, double pixelRatio, bool sdf})>
  _buildEventFrameSprite() async {
    const ratio = 3.0;
    const cell = 28.0;
    const spread = 4.0;
    final halfSide = 14.0 * math.sqrt2 / 2.0;
    const halfStroke = 0.65;
    final image = await _buildAnalyticalSdfImage(
      cell: cell,
      ratio: ratio,
      spread: spread,
      signedDistance: (dx, dy) {
        final qx = dx.abs() - halfSide;
        final qy = dy.abs() - halfSide;
        final boxDist =
            math.sqrt(
              math.max(qx, 0.0) * math.max(qx, 0.0) +
                  math.max(qy, 0.0) * math.max(qy, 0.0),
            ) +
            math.min(math.max(qx, qy), 0.0);
        return boxDist.abs() - halfStroke;
      },
    );
    return (image: image, pixelRatio: ratio, sdf: true);
  }

  static ({ui.Image image, double pixelRatio, bool sdf}) _buildLabelSprite(
    String label,
    bool isEvent,
    double dpr,
  ) {
    final tp = TextPainter(
      text: TextSpan(
        text: label,
        style: TextStyle(
          color: isEvent ? const Color(0xFF00FF00) : const Color(0xFFC0C0C0),
          fontSize: 13,
          fontFamily: 'Calibri',
          fontFamilyFallback: const ['MPLUSRounded1c'],
          height: 1.0,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    final w = tp.width + 4.0;
    final h = tp.height + 4.0;
    final pxW = math.max(1, (w * dpr).ceil());
    final pxH = math.max(1, (h * dpr).ceil());
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(dpr, dpr);
    tp.paint(canvas, const Offset(2.0, 2.0));
    tp.dispose();
    final picture = recorder.endRecording();
    final image = picture.toImageSync(pxW, pxH);
    picture.dispose();
    return (image: image, pixelRatio: dpr, sdf: false);
  }

  void _syncGpuOverlay(BuildContext context) {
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
      _gpuUploadedGlyphs = null;
      _gpuLabelSpriteCount = 0;
      _lastSampleUs = -_intervalUs;
      _gpuHasEvents = false;
      _gpuSyncGeneration++;
      _gpuCommitted = false;
      _gpuEventTimer?.cancel();
      _gpuEventTimer = null;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuGroupId));
      }
    }

    if (controller == null) return;

    if (_glyphs.isEmpty) {
      if (_gpuCommitted || _gpuUploadedGlyphs != null) {
        _gpuUploadedGlyphs = null;
        _gpuHasEvents = false;
        _gpuSyncGeneration++;
        _gpuCommitted = false;
        _gpuEventTimer?.cancel();
        _gpuEventTimer = null;
        unawaited(controller.removeGroup(_gpuGroupId));
      }
      return;
    }

    if (identical(_gpuUploadedGlyphs, _glyphs)) {
      _syncGpuEventBlinkTimer();
      return;
    }

    final useWorker = controller.usesFdsnWorkerBytes;
    if (useWorker && (_packedBusy || !_sampleDue())) return;
    if (useWorker) {
      _packedBusy = true;
      _lastSampleUs = _displayUs;
    }
    final uploadGlyphs = _glyphs;
    _gpuUploadedGlyphs = uploadGlyphs;
    final generation = ++_gpuSyncGeneration;
    final dpr = ((MediaQuery.devicePixelRatioOf(context) * 2).round() / 2)
        .clamp(1.0, 3.0);
    final dprTag = dpr.toStringAsFixed(1);

    final imageBuilders =
        <
          String,
          FutureOr<({ui.Image image, double pixelRatio, bool sdf})> Function()
        >{};

    for (final shape in SeedLinkMarkerShape.values) {
      final id = 'rq_fdsn_shape_${shape.index}';
      if (!controller.hasRegisteredImage(id)) {
        imageBuilders[id] = () => _buildShapeSprite(shape);
      }
    }
    const eventFrameId = 'rq_fdsn_evframe';
    if (!controller.hasRegisteredImage(eventFrameId)) {
      imageBuilders[eventFrameId] = _buildEventFrameSprite;
    }

    final rows = useWorker ? FdsnDisplayRows(uploadGlyphs.length) : null;
    final features = useWorker ? null : <Map<String, Object?>>[];
    final labelIds = <String>[];
    final labelCache = <(bool, String), int>{};
    final packSection = MapDragTrace.begin('RQ/fdsn.display.pack');
    try {
      var hasEvents = false;
      for (final glyph in uploadGlyphs) {
        final lat = glyph.coordinate.latitude;
        final lon = glyph.coordinate.longitude;
        if (!lat.isFinite || !lon.isFinite) continue;
        final event = glyph.eventColor;
        if (event != null) hasEvents = true;
        var labelIndex = -1;
        if (glyph.label.isNotEmpty) {
          final isEv = event != null;
          labelIndex = labelCache.putIfAbsent((isEv, glyph.label), () {
            final id = 'rq_fdsn_lbl_${dprTag}_${isEv ? 1 : 0}_${glyph.label}';
            final already = controller.hasRegisteredImage(id);
            if (!already && _gpuLabelSpriteCount >= _maxGpuLabelSprites)
              return -1;
            if (!already) {
              _gpuLabelSpriteCount++;
              final text = glyph.label;
              imageBuilders[id] = () => _buildLabelSprite(text, isEv, dpr);
            }
            labelIds.add(id);
            return labelIds.length - 1;
          });
        }
        if (rows != null) {
          rows.add(
            lon,
            lat,
            glyph.shape.index,
            glyph.color,
            glyph.level,
            event,
            labelIndex,
          );
        } else {
          features!.add({
            'type': 'Feature',
            'geometry': {
              'type': 'Point',
              'coordinates': [lon, lat],
            },
            'properties': {
              'img': 'rq_fdsn_shape_${glyph.shape.index}',
              'c': VectorBasemapGpuOverlayController.rgbHex(Color(glyph.color)),
              'sk': glyph.level,
              if (event != null)
                'ec': VectorBasemapGpuOverlayController.rgbHex(Color(event)),
              if (labelIndex >= 0) 'lbl': labelIds[labelIndex],
            },
          });
        }
      }
      _gpuHasEvents = hasEvents;
    } finally {
      MapDragTrace.end(packSection);
    }
    // Matches SeedLinkStationStyle.markerScale(fmZoom) for overview zooms
    // (0.5..1.0 across mlZoom 4..6) and scales gently up to 1.45 when zoomed
    // in closely (mlZoom 11.5) so FDSN shapes stay legible on mobile screens.
    const scaleExpr = ml.Expression<num>.raw([
      'interpolate',
      ['linear'],
      ['zoom'],
      4.0,
      0.5,
      6.0,
      1.0,
      11.5,
      1.45,
    ]);
    final blinkOpacity = _gpuEventBlinkOn ? 1.0 : 0.0;

    List<ml.StyleLayer> buildLayers(String sourceId) => [
      ml.SymbolStyleLayer(
        id: 'rq_lyr_${_gpuGroupId}_shapes',
        sourceId: sourceId,
        iconImage: const ml.Expression<String>.raw(['get', 'img']),
        iconColor: const ml.Expression<Color>.raw(['get', 'c']),
        iconSize: scaleExpr,
        sortKey: const ml.Expression<num>.raw(['get', 'sk']),
        zOrder: const ml.Literal(ml.SymbolZOrder.source),
        iconAllowOverlap: const ml.Literal(true),
        iconIgnorePlacement: const ml.Literal(true),
        iconAnchor: const ml.Literal(ml.IconAnchor.center),
        iconPitchAlignment: const ml.Literal(ml.IconPitchAlignment.viewport),
        iconRotationAlignment: const ml.Literal(
          ml.IconRotationAlignment.viewport,
        ),
      ),
      ml.SymbolStyleLayer(
        id: 'rq_lyr_${_gpuGroupId}_events',
        sourceId: sourceId,
        filter: const ml.Expression<bool>.raw(['has', 'ec']),
        iconImage: const ml.Literal(eventFrameId),
        iconColor: const ml.Expression<Color>.raw(['get', 'ec']),
        iconSize: scaleExpr,
        iconOpacity: ml.Literal(blinkOpacity),
        iconOpacityTransition: const ml.StyleTransition(
          duration: Duration.zero,
        ),
        iconAllowOverlap: const ml.Literal(true),
        iconIgnorePlacement: const ml.Literal(true),
        iconAnchor: const ml.Literal(ml.IconAnchor.center),
        iconPitchAlignment: const ml.Literal(ml.IconPitchAlignment.viewport),
        iconRotationAlignment: const ml.Literal(
          ml.IconRotationAlignment.viewport,
        ),
      ),
      ml.SymbolStyleLayer(
        id: 'rq_lyr_${_gpuGroupId}_labels',
        sourceId: sourceId,
        minZoom: SeedLinkStationStyle.labelMinZoom - 1.0,
        filter: const ml.Expression<bool>.raw(['has', 'lbl']),
        iconImage: const ml.Expression<String>.raw(['get', 'lbl']),
        iconOffset: const ml.Literal(Offset(0, 14)),
        sortKey: const ml.Expression<num>.raw(['get', 'sk']),
        zOrder: const ml.Literal(ml.SymbolZOrder.source),
        iconAllowOverlap: const ml.Literal(true),
        iconIgnorePlacement: const ml.Literal(true),
        iconAnchor: const ml.Literal(ml.IconAnchor.center),
        iconPitchAlignment: const ml.Literal(ml.IconPitchAlignment.viewport),
        iconRotationAlignment: const ml.Literal(
          ml.IconRotationAlignment.viewport,
        ),
      ),
    ];
    bool current() =>
        mounted &&
        generation == _gpuSyncGeneration &&
        identical(controller, _activeGpuController) &&
        !controller.isDisposed;
    unawaited(
      Future<bool>(() async {
            if (!current()) return false;
            if (imageBuilders.isNotEmpty &&
                !await controller.ensureImages(imageBuilders)) {
              return false;
            }
            if (!current()) return false;
            if (rows != null) {
              final frame =
                  await (widget.diagnostics?.displayEncoder ?? _encoder.encode)(
                    rows,
                    labelIds,
                  );
              if (!current()) return false;
              _lastSampleUs = _displayUs;
              return controller.upsertFdsnWorkerBytes(
                groupId: _gpuGroupId,
                text: frame.text,
                bytes: frame.bytes,
                buildLayers: buildLayers,
                isCurrent: current,
              );
            }
            return controller.upsertGeoJsonGroup(
              groupId: _gpuGroupId,
              slot: VectorBasemapGpuLayerSlot.stationIcons,
              data: ml.GeoJsonData.json({
                'type': 'FeatureCollection',
                'features': features!,
              }),
              buildLayers: buildLayers,
            );
          })
          .then(
            (ok) {
              if (!current()) return;
              if (!ok) {
                _gpuUploadedGlyphs = null;
                if (useWorker)
                  FlutterError.reportError(
                    FlutterErrorDetails(
                      exception: StateError(
                        'FDSN native display commit rejected',
                      ),
                      library: 'FDSN map',
                    ),
                  );
              }
              _gpuCommitted = ok;
              _syncGpuEventBlinkTimer();
            },
            onError: (Object error, StackTrace stack) {
              if (!current()) return;
              _gpuCommitted = false;
              FlutterError.reportError(
                FlutterErrorDetails(
                  exception: error,
                  stack: stack,
                  library: 'FDSN map',
                ),
              );
            },
          )
          .whenComplete(() {
            if (useWorker) _packedBusy = false;
            if (mounted) setState(() {});
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final crs = MapOptions.of(context).crs;
    final gpu = VectorBasemapGpuOverlayScope.maybeOf(context);
    final batch =
        gpu != null &&
        gpu.allowStationDots &&
        gpu.controller.usesFdsnWorkerBytes;
    if (_dirty || _crs != crs) {
      // Empty/withdrawn data clears immediately, even while a prior job is in flight.
      final immediate =
          !batch ||
          widget.stations.isEmpty ||
          _crs != crs ||
          !identical(gpu?.controller, _activeGpuController);
      if (immediate || (!_packedBusy && _sampleDue(_lastPrepUs))) {
        if (batch) {
          _lastPrepUs = _displayUs;
          widget.diagnostics?.sampledDisplayFrames++;
        }
        MapDragTrace.measure('RQ/fdsn.display.prepare', () => _prepare(crs));
      }
    }
    _syncGpuOverlay(context);
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }
    final camera = MapCamera.of(context);
    if (_glyphs.isEmpty) return const SizedBox.shrink();
    _scene.prepare(
      camera,
      _glyphs,
      MediaQuery.devicePixelRatioOf(context),
      widget.diagnostics,
    );
    final bounds = _scene.bounds;
    return IgnorePointer(
      child: MobileLayerTransformer(
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: bounds.width,
          maxWidth: bounds.width,
          minHeight: bounds.height,
          maxHeight: bounds.height,
          child: Transform.translate(
            offset: bounds.topLeft - camera.pixelOrigin,
            child: SizedBox.fromSize(
              size: bounds.size,
              child: Stack(
                children: [
                  RepaintBoundary(
                    child: CustomPaint(
                      size: bounds.size,
                      isComplex: true,
                      painter: _FdsnPainter(_scene.picture, widget.diagnostics),
                    ),
                  ),
                  if (_scene.events != null)
                    _EventBlink(
                      picture: _scene.events!,
                      size: bounds.size,
                      diagnostics: widget.diagnostics,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _gpuSyncGeneration++;
    _displayWake?.cancel();
    _encoder.dispose();
    _gpuEventTimer?.cancel();
    _gpuEventTimer = null;
    final gpuController = _activeGpuController;
    _activeGpuController = null;
    if (gpuController != null && !gpuController.isDisposed) {
      unawaited(gpuController.removeGroup(_gpuGroupId));
    }
    _lifecycle?.dispose();
    _expiry?.cancel();
    SeedLinkStationStyle.shape.removeListener(_scaleChanged);
    FdsnIntensity.scale.removeListener(_scaleChanged);
    _scene.clear();
    super.dispose();
  }
}

const _mmiColors = [
  0xFFE8F6FF,
  0xFFACD8E9,
  0xFF7BE1F1,
  0xFFB9F26C,
  0xFFFFFF00,
  0xFFFFD200,
  0xFFFF9600,
  0xFFFF0000,
  0xFFC80000,
  0xFFC800A0,
];

class _StationGlyph {
  const _StationGlyph(
    this.coordinate,
    this.point,
    this.color,
    this.label,
    this.level,
    this.shape,
    this.eventColor,
  );
  final LatLng coordinate;
  final Offset point;
  final int color;
  final String label;
  final int level;
  final SeedLinkMarkerShape shape;
  final int? eventColor;
}

class _FdsnPainter extends CustomPainter {
  const _FdsnPainter(this.picture, this.diagnostics);
  final ui.Picture picture;
  final FdsnLayerDiagnostics? diagnostics;
  @override
  void paint(Canvas canvas, Size size) {
    diagnostics?.paints++;
    canvas.drawPicture(picture);
  }

  @override
  bool shouldRepaint(_FdsnPainter old) => !identical(picture, old.picture);
}

// No timer or full station-layer repaint for an idle map.
class _EventBlink extends StatefulWidget {
  const _EventBlink({
    required this.picture,
    required this.size,
    this.diagnostics,
  });
  final ui.Picture picture;
  final Size size;
  final FdsnLayerDiagnostics? diagnostics;
  @override
  State<_EventBlink> createState() => _EventBlinkState();
}

class _EventBlinkState extends State<_EventBlink> {
  final _pulse = ValueNotifier(0);
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    _tick();
  }

  void _tick() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _pulse.value = now ~/ 500;
    _timer = Timer(Duration(milliseconds: 500 - now % 500), _tick);
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: CustomPaint(
      size: widget.size,
      painter: _EventPainter(widget.picture, _pulse, widget.diagnostics),
    ),
  );
  @override
  void dispose() {
    _timer?.cancel();
    _pulse.dispose();
    super.dispose();
  }
}

class _EventPainter extends CustomPainter {
  _EventPainter(this.picture, this.pulse, this.diagnostics)
    : super(repaint: pulse);
  final ui.Picture picture;
  final ValueNotifier<int> pulse;
  final FdsnLayerDiagnostics? diagnostics;
  @override
  void paint(Canvas canvas, Size size) {
    diagnostics?.eventPaints++;
    if (pulse.value.isEven) canvas.drawPicture(picture);
  }

  @override
  bool shouldRepaint(_EventPainter old) => !identical(picture, old.picture);
}

// Retained viewport plus margin, translated outside its repaint boundary.
class _FdsnScene {
  final _atlas = _StationAtlas();
  final _index = _GlyphSpatialIndex();
  Float32List _transforms = Float32List(0), _rectangles = Float32List(0);
  Int32List _colors = Int32List(0);
  final _paint = Paint()..filterQuality = FilterQuality.low;
  ui.Picture? _picture, events;
  Rect _bounds = Rect.zero;
  double? _zoom, _world;
  bool _showLabels = false;
  double _markerScale = 1;
  List<_StationGlyph>? _sourceGlyphs;
  List<(_StationGlyph, Offset)> _visibleGlyphs = const [];
  Rect get bounds => _bounds;
  ui.Picture get picture => _picture!;

  void clear() {
    _picture?.dispose();
    events?.dispose();
    _picture = events = null;
    _sourceGlyphs = null;
    _visibleGlyphs = const [];
    _atlas.dispose();
    _index.clear();
    _transforms = _rectangles = Float32List(0);
    _colors = Int32List(0);
  }

  void prepare(
    MapCamera camera,
    List<_StationGlyph> glyphs,
    double pixelRatio,
    FdsnLayerDiagnostics? diagnostics,
  ) {
    final visibleBounds = (camera.pixelOrigin & camera.size).inflate(72);
    final world = camera.getWorldWidthAtZoom();
    final viewChanged =
        _picture == null ||
        _zoom != camera.zoom ||
        _world != world ||
        !_bounds.contains(visibleBounds.topLeft) ||
        !_bounds.contains(visibleBounds.bottomRight);
    if (viewChanged) {
      _zoom = camera.zoom;
      _showLabels = camera.zoom >= SeedLinkStationStyle.labelMinZoom;
      _markerScale = SeedLinkStationStyle.markerScale(camera.zoom);
      _world = world;
      _bounds = visibleBounds.inflate(128);
    }
    final densityChanged = _atlas.pixelRatio != pixelRatio;
    if (!viewChanged && !densityChanged && identical(_sourceGlyphs, glyphs)) {
      return;
    }
    if (!identical(_sourceGlyphs, glyphs)) {
      final previous = _sourceGlyphs;
      // Color/number changes leave the zoom-zero spatial index intact.
      if (previous == null ||
          previous.length != glyphs.length ||
          Iterable<int>.generate(glyphs.length)
              .any((i) => previous[i].point != glyphs[i].point)) {
        _index.prepare(glyphs, diagnostics);
      }
    }
    final visible = _select(camera, glyphs, diagnostics);
    _sourceGlyphs = glyphs;
    final samePixels =
        visible.length == _visibleGlyphs.length &&
        Iterable<int>.generate(visible.length).every((i) {
          final a = visible[i], b = _visibleGlyphs[i];
          return a.$2 == b.$2 &&
              a.$1.color == b.$1.color &&
              a.$1.shape == b.$1.shape &&
              a.$1.eventColor == b.$1.eventColor &&
              (!_showLabels || a.$1.label == b.$1.label);
        });
    if (viewChanged || densityChanged || !samePixels) {
      _picture?.dispose();
      events?.dispose();
      events = null;
      _visibleGlyphs = visible;
      _atlas.prepare(pixelRatio, diagnostics);
      final recorder = ui.PictureRecorder();
      _record(Canvas(recorder), diagnostics);
      _picture = recorder.endRecording();
      diagnostics?.pictureRecordings++;
    }
  }

  List<(_StationGlyph, Offset)> _select(
    MapCamera camera,
    List<_StationGlyph> glyphs,
    FdsnLayerDiagnostics? diagnostics,
  ) {
    final factor = camera.getZoomScale(camera.zoom, 0);
    final world = camera.getWorldWidthAtZoom();
    final selected = <(_StationGlyph, Offset)>[];
    final candidates = _index.query(_bounds, factor, world);
    final count = candidates?.length ?? glyphs.length;
    diagnostics?.selectionVisits += count;
    final buckets = List.generate(81, (_) => <(_StationGlyph, Offset)>[]);
    for (var i = 0; i < count; i++) {
      final glyph = glyphs[candidates == null ? i : candidates[i]];
      final p = glyph.point * factor;
      if (p.dy < _bounds.top || p.dy > _bounds.bottom) continue;
      final first = world > 0 ? ((_bounds.left - p.dx) / world).ceil() : 0;
      final last = world > 0 ? ((_bounds.right - p.dx) / world).floor() : 0;
      for (var copy = first; copy <= last; copy++) {
        final shifted = Offset(p.dx + copy * world, p.dy);
        if (_bounds.contains(shifted)) {
          buckets[glyph.level + 1].add((glyph, shifted - _bounds.topLeft));
        }
      }
    }
    for (final bucket in buckets) {
      selected.addAll(bucket);
    }
    return selected;
  }

  void _record(Canvas canvas, FdsnLayerDiagnostics? diagnostics) {
    if (_visibleGlyphs.isEmpty) return;
    var count = _visibleGlyphs.length;
    if (_showLabels) {
      for (final item in _visibleGlyphs) {
        count += item.$1.label.length;
      }
    }
    if (_colors.length < count) {
      final capacity = math.max(count, _colors.length * 2);
      _transforms = Float32List(capacity * 4);
      _rectangles = Float32List(capacity * 4);
      _colors = Int32List(capacity);
      diagnostics?.bufferAllocations++;
    }
    final inverse = 1 / _atlas.pixelRatio;
    final cell = _atlas.cellPixels.toDouble();
    final half = cell * inverse / 2;
    var n = 0;
    void sprite(int slot, double x, double y, int color, [double scale = 1]) {
      final i = n * 4;
      _transforms[i] = inverse * scale;
      _transforms[i + 2] = x;
      _transforms[i + 3] = y;
      _rectangles[i] = (slot % _StationAtlas.columns) * cell;
      _rectangles[i + 1] = (slot ~/ _StationAtlas.columns) * cell;
      _rectangles[i + 2] = _rectangles[i] + cell;
      _rectangles[i + 3] = _rectangles[i + 1] + cell;
      _colors[n++] = color;
    }

    ui.PictureRecorder? eventRecorder;
    Canvas? eventCanvas;
    final framePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final (glyph, point) in _visibleGlyphs) {
      sprite(
        glyph.shape.index,
        point.dx - half * _markerScale,
        point.dy - half * _markerScale,
        glyph.color,
        _markerScale,
      );
      if (_showLabels) {
        var width = 0.0;
        for (final code in glyph.label.codeUnits) {
          width += _atlas.advance[code]!;
        }
        var x = point.dx - width / 2;
        for (final code in glyph.label.codeUnits) {
          sprite(
            _atlas.digits[code]!,
            x - 2,
            point.dy + 13 + 7 * _markerScale - _atlas.baseline,
            glyph.eventColor == null ? 0xFFC0C0C0 : 0xFF00FF00,
          );
          x += _atlas.advance[code]!;
        }
      }
      if (glyph.eventColor != null) {
        eventRecorder ??= ui.PictureRecorder();
        eventCanvas ??= Canvas(eventRecorder);
        framePaint.color = Color(glyph.eventColor!);
        eventCanvas.drawRect(
          Rect.fromCenter(
            center: point,
            width: 14 * math.sqrt2 * _markerScale,
            height: 14 * math.sqrt2 * _markerScale,
          ),
          framePaint,
        );
      }
    }
    events = eventRecorder?.endRecording();
    canvas.drawRawAtlas(
      _atlas.image!,
      Float32List.sublistView(_transforms, 0, n * 4),
      Float32List.sublistView(_rectangles, 0, n * 4),
      Int32List.sublistView(_colors, 0, n),
      BlendMode.modulate,
      null,
      _paint,
    );
    diagnostics?.recordedStations += _visibleGlyphs.length;
    diagnostics?.atlasDraws++;
  }
}

/// Zoom-zero grid. Queries only prune candidates: the original exact bounds,
/// wrapping and stable paint order are still applied by the scene.
class _GlyphSpatialIndex {
  static const cell = 4.0;
  final _cells = <(int, int), List<int>>{};
  Rect _extent = Rect.zero;
  int _length = 0;

  void clear() {
    _cells.clear();
    _length = 0;
  }

  void prepare(List<_StationGlyph> glyphs, FdsnLayerDiagnostics? diagnostics) {
    clear();
    _length = glyphs.length;
    if (glyphs.length < 128) return;
    var left = double.infinity, top = double.infinity;
    var right = double.negativeInfinity, bottom = double.negativeInfinity;
    for (var i = 0; i < glyphs.length; i++) {
      final p = glyphs[i].point;
      left = math.min(left, p.dx);
      right = math.max(right, p.dx);
      top = math.min(top, p.dy);
      bottom = math.max(bottom, p.dy);
      _cells
          .putIfAbsent(((p.dx / cell).floor(), (p.dy / cell).floor()), () => [])
          .add(i);
    }
    _extent = Rect.fromLTRB(left, top, right, bottom);
    diagnostics?.spatialIndexBuilds++;
  }

  List<int>? query(Rect pixels, double factor, double world) {
    if (_length < 128 || !factor.isFinite || factor <= 0) return null;
    final bounds = Rect.fromLTRB(
      pixels.left / factor,
      pixels.top / factor,
      pixels.right / factor,
      pixels.bottom / factor,
    ).inflate(1e-9);
    // Dense/full-world views are cheaper as one linear scan, without a set/sort.
    if (bounds.width >= _extent.width * .5 &&
        bounds.height >= _extent.height * .5) {
      return null;
    }
    final top = math.max(bounds.top, _extent.top),
        bottom = math.min(bounds.bottom, _extent.bottom);
    if (bottom < top) return const [];
    final width = world / factor;
    final first = width > 0
        ? ((bounds.left - _extent.right) / width).ceil()
        : 0;
    final last = width > 0
        ? ((bounds.right - _extent.left) / width).floor()
        : 0;
    final found = <int>{};
    for (var copy = first; copy <= last; copy++) {
      final left = math.max(bounds.left - copy * width, _extent.left);
      final right = math.min(bounds.right - copy * width, _extent.right);
      for (var x = (left / cell).floor(); x <= (right / cell).floor(); x++) {
        for (var y = (top / cell).floor(); y <= (bottom / cell).floor(); y++) {
          final entries = _cells[(x, y)];
          if (entries != null) found.addAll(entries);
        }
      }
    }
    return found.toList()..sort();
  }
}

// Four white shapes and fourteen white characters, tinted in one GPU batch.
// Numeric changes never allocate TextPainters or grow the atlas.
class _StationAtlas {
  static const columns = 8;
  static const characters = '0123456789.-e+';
  final digits = <int, int>{};
  final advance = <int, double>{};
  ui.Image? image;
  double pixelRatio = 0, baseline = 0;
  int cellPixels = 0;

  void prepare(double ratio, FdsnLayerDiagnostics? diagnostics) {
    if (image != null && pixelRatio == ratio) return;
    pixelRatio = ratio;
    cellPixels = (24 * ratio).ceil();
    final cell = cellPixels / ratio;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)..scale(ratio);
    final paint = Paint()..color = Colors.white;
    for (final shape in SeedLinkMarkerShape.values) {
      final point = Offset(
        (shape.index % columns + .5) * cell,
        (shape.index ~/ columns + .5) * cell,
      );
      canvas.drawPath(markerPath(point, shape), paint);
    }
    for (var i = 0; i < characters.length; i++) {
      final code = characters.codeUnitAt(i);
      final slot = SeedLinkMarkerShape.values.length + i;
      digits[code] = slot;
      final text = TextPainter(
        text: TextSpan(
          text: characters[i],
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontFamily: 'Calibri',
            fontFamilyFallback: ['MPLUSRounded1c'],
            height: 1,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      advance[code] = text.width;
      baseline = text.computeDistanceToActualBaseline(TextBaseline.alphabetic);
      text.paint(
        canvas,
        Offset((slot % columns) * cell + 2, (slot ~/ columns) * cell + 2),
      );
      text.dispose();
    }
    final picture = recorder.endRecording();
    final slots = SeedLinkMarkerShape.values.length + characters.length;
    final next = picture.toImageSync(
      columns * cellPixels,
      (slots / columns).ceil() * cellPixels,
    );
    picture.dispose();
    image?.dispose();
    image = next;
    diagnostics?.atlasBuilds++;
    diagnostics?.atlasSlots = slots;
  }

  void dispose() {
    image?.dispose();
    image = null;
    digits.clear();
    advance.clear();
  }

  static Path markerPath(Offset point, SeedLinkMarkerShape shape) {
    final path = Path();
    const radius = 7.0;
    switch (shape) {
      case SeedLinkMarkerShape.circle:
        path.addOval(Rect.fromCircle(center: point, radius: radius));
      case SeedLinkMarkerShape.square:
        final side = radius * 1.41 * math.sqrt2;
        path.addRect(Rect.fromCenter(center: point, width: side, height: side));
      case SeedLinkMarkerShape.triangle:
      case SeedLinkMarkerShape.invertedTriangle:
        final direction = shape == SeedLinkMarkerShape.triangle ? 1.0 : -1.0;
        const extent = radius * 1.41;
        final x = extent * math.sqrt(3) / 2;
        path
          ..moveTo(point.dx, point.dy - extent * direction)
          ..lineTo(point.dx + x, point.dy + extent * .5 * direction)
          ..lineTo(point.dx - x, point.dy + extent * .5 * direction)
          ..close();
    }
    return path;
  }
}
