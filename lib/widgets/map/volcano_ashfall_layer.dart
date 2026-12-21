import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../models/unified_quake_data.dart';
import '../../models/volcano_event_data.dart';
import 'vector_basemap_gpu_overlays.dart';

/// Displays the official JMA AshInfo geometry for the currently applicable
/// ashfall forecast window. It has no data fetching or camera behavior.
class VolcanoAshfallLayer extends StatefulWidget {
  final List<UnifiedQuakeData> events;

  const VolcanoAshfallLayer({super.key, required this.events});

  static List<Polygon> polygonsForWindow(VolcanoAshfallWindow window) {
    final polygons = <Polygon>[];
    final items = window.items.toList()
      ..sort((a, b) => _paintOrder(a).compareTo(_paintOrder(b)));
    for (final item in items) {
      final style = _styleFor(item);
      for (final coordinates in item.polygons) {
        if (coordinates.length < 3) continue;
        polygons.add(
          Polygon(
            points: coordinates
                .map((point) => LatLng(point.latitude, point.longitude))
                .toList(growable: false),
            color: style.fill,
            borderColor: style.border,
            borderStrokeWidth: style.borderWidth,
          ),
        );
      }
    }
    return polygons;
  }

  @override
  State<VolcanoAshfallLayer> createState() => _VolcanoAshfallLayerState();
}

class _VolcanoAshfallLayerState extends State<VolcanoAshfallLayer> {
  static int _nextGpuGroupSeq = 0;

  Timer? _windowTimer;
  AppLifecycleListener? _lifecycle;
  DateTime _now = DateTime.now();

  late final String _gpuGroupId = 'ashfall_${++_nextGpuGroupSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  String? _gpuUploadedSignature;
  int _gpuSyncGeneration = 0;

  @override
  void initState() {
    super.initState();
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      _lifecycle = AppLifecycleListener(onShow: _refreshWindow);
    }
    _syncTimer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuOverlay();
  }

  @override
  void didUpdateWidget(covariant VolcanoAshfallLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimer();
    _syncGpuOverlay();
  }

  @override
  void dispose() {
    _gpuSyncGeneration++;
    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_gpuGroupId));
    }
    _lifecycle?.dispose();
    _windowTimer?.cancel();
    super.dispose();
  }

  void _syncTimer() {
    final hasWindows = widget.events.any(
      (event) => event.volcanoEvent?.hasAshfallForecast ?? false,
    );
    if (!hasWindows) {
      _windowTimer?.cancel();
      _windowTimer = null;
      return;
    }
    _windowTimer ??= Timer.periodic(
      const Duration(seconds: 30),
      (_) => _refreshWindow(),
    );
  }

  void _refreshWindow() {
    if (mounted && _windowTimer != null) {
      setState(() => _now = DateTime.now());
      _syncGpuOverlay();
    }
  }

  List<Polygon> _collectPolygons() {
    final polygons = <Polygon>[];
    for (final event in widget.events) {
      final window = event.volcanoEvent?.mapAshfallWindow(now: _now);
      if (window == null) continue;
      polygons.addAll(VolcanoAshfallLayer.polygonsForWindow(window));
    }
    return polygons;
  }

  void _syncGpuOverlay() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller = gpuScope != null && !gpuScope.controller.isDisposed
        ? gpuScope.controller
        : null;

    if (!identical(controller, _activeGpuController)) {
      final previous = _activeGpuController;
      _activeGpuController = controller;
      _gpuUploadedSignature = null;
      _gpuSyncGeneration++;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuGroupId));
      }
    }

    if (controller == null) return;

    final polygons = _collectPolygons();
    if (polygons.isEmpty) {
      if (_gpuUploadedSignature != null) {
        _gpuUploadedSignature = null;
        _gpuSyncGeneration++;
        unawaited(controller.removeGroup(_gpuGroupId));
      }
      return;
    }

    final sigBuf = StringBuffer()..write(polygons.length);
    for (final p in polygons) {
      sigBuf
        ..write('|')
        ..write(p.color?.toARGB32() ?? 0)
        ..write(':')
        ..write(p.points.length)
        ..write(':')
        ..write(p.points.first.latitude.toStringAsFixed(3));
    }
    final sig = sigBuf.toString();
    if (_gpuUploadedSignature == sig) return;
    _gpuUploadedSignature = sig;
    final generation = ++_gpuSyncGeneration;

    final features = <Map<String, Object?>>[];
    for (final p in polygons) {
      if (p.points.length < 3 || p.color == null) continue;
      final ring = <List<double>>[
        for (final pt in p.points)
          if (pt.latitude.isFinite && pt.longitude.isFinite)
            [pt.longitude, pt.latitude],
      ];
      if (ring.length < 3) continue;
      if (ring.first[0] != ring.last[0] || ring.first[1] != ring.last[1]) {
        ring.add([ring.first[0], ring.first[1]]);
      }
      features.add({
        'type': 'Feature',
        'geometry': {
          'type': 'Polygon',
          'coordinates': [ring],
        },
        'properties': {
          'fc': VectorBasemapGpuOverlayController.rgbHex(p.color!),
          'fo': p.color!.a.clamp(0.0, 1.0),
          'bc': VectorBasemapGpuOverlayController.rgbHex(p.borderColor),
          'bo': p.borderColor.a.clamp(0.0, 1.0),
          'bw': p.borderStrokeWidth,
        },
      });
    }

    unawaited(
      controller
          .upsertGeoJsonGroup(
            groupId: _gpuGroupId,
            slot: VectorBasemapGpuLayerSlot.intensityFill,
            data: ml.GeoJsonData.json({
              'type': 'FeatureCollection',
              'features': features,
            }),
            buildLayers: (sourceId) => [
              ml.FillStyleLayer(
                id: 'rq_lyr_${_gpuGroupId}_fill',
                sourceId: sourceId,
                color: const ml.Expression<Color>.raw(['get', 'fc']),
                opacity: const ml.Expression<num>.raw(['get', 'fo']),
              ),
              ml.LineStyleLayer(
                id: 'rq_lyr_${_gpuGroupId}_line',
                sourceId: sourceId,
                color: const ml.Expression<Color>.raw(['get', 'bc']),
                opacity: const ml.Expression<num>.raw(['get', 'bo']),
                width: const ml.Expression<num>.raw(['get', 'bw']),
              ),
            ],
          )
          .then((ok) {
            if (!mounted ||
                generation != _gpuSyncGeneration ||
                !identical(controller, _activeGpuController)) {
              return;
            }
            if (!ok) _gpuUploadedSignature = null;
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }
    final polygons = _collectPolygons();
    if (polygons.isEmpty) return const SizedBox.shrink();
    return RepaintBoundary(child: PolygonLayer(polygons: polygons));
  }
}

_AshfallStyle _styleFor(VolcanoAshfallItem item) {
  switch (_paintOrder(item)) {
    case 3:
      return _AshfallStyle(
        fill: const Color(0xFFFF5B39).withValues(alpha: 0.24),
        border: const Color(0xFFFF6A45).withValues(alpha: 0.9),
        borderWidth: 1.35,
      );
    case 2:
      return _AshfallStyle(
        fill: const Color(0xFFE04444).withValues(alpha: 0.38),
        border: const Color(0xFFFF6262).withValues(alpha: 0.95),
        borderWidth: 1.35,
      );
    case 1:
      return _AshfallStyle(
        fill: const Color(0xFFFFD34A).withValues(alpha: 0.3),
        border: const Color(0xFFFFD34A).withValues(alpha: 0.9),
        borderWidth: 1.2,
      );
    default:
      return _AshfallStyle(
        fill: const Color(0xFFB8C4D0).withValues(alpha: 0.2),
        border: const Color(0xFFD5DFE8).withValues(alpha: 0.82),
        borderWidth: 1.1,
      );
  }
}

int _paintOrder(VolcanoAshfallItem item) {
  if (item.phenomenonCode == '75' || item.phenomenon.contains('噴石')) {
    return 3;
  }
  return switch (item.phenomenonCode) {
    '73' => 2,
    '72' => 1,
    _ => 0,
  };
}

class _AshfallStyle {
  final Color fill;
  final Color border;
  final double borderWidth;

  const _AshfallStyle({
    required this.fill,
    required this.border,
    required this.borderWidth,
  });
}
