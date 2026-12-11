import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../core/utils/topojson_loader.dart';
import '../../core/event_animation_clock.dart';
import '../../models/tsunami_message.dart';

import 'package:latlong2/latlong.dart';

import 'vector_basemap_gpu_overlays.dart';
import 'cut17_tsunami_native_markers.dart' show tsunamiCoastSlot;

class TsunamiOutline {
  const TsunamiOutline({
    required this.points,
    required this.className,
    this.strokeArgb,
  });
  final List<LatLng> points;
  final String className;
  final int? strokeArgb;
}

class TsunamiLayer extends StatefulWidget {
  final TsunamiMessage? tsunami;
  final String source;
  final List<TsunamiOutline>? outlines;

  /// Presentation clock for replay; source bulletin timestamps stay unchanged.
  final DateTime Function()? now;

  const TsunamiLayer({
    super.key,
    this.tsunami,
    this.source = 'jp',
    this.now,
    this.outlines,
  });

  @override
  State<TsunamiLayer> createState() => _TsunamiLayerState();
}

class _TsunamiLayerState extends State<TsunamiLayer> {
  static int _nextGpuGroupSeq = 0;

  TopoJsonData? _topoData;
  bool _loading = false;
  String _lastSource = '';
  EventAnimationLease? _clockLease;

  late final String _gpuGroupId = 'tsunami_${++_nextGpuGroupSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  String? _gpuUploadedSignature;
  bool _gpuCommitted = false;
  int _gpuSyncGeneration = 0;
  bool _lastGpuBlinkVisible = true;

  DateTime get _now => widget.now?.call() ?? DateTime.now();

  static const Map<String, int> _tsunamiColors = {
    'blue': 0xFF3399FF,
    'yellow': 0xFFEECC00,
    'red': 0xFFCC3333,
    'purple': 0xFF991199,
    'gray': 0xFF888888,
  };

  @override
  void initState() {
    super.initState();
    _loadData();
    _syncClock();
    EventAnimationClock.instance.blink2Fps.addListener(_onGpuBlinkTick);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuOverlay();
  }

  @override
  void didUpdateWidget(covariant TsunamiLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    // A reused widget must not leave the former bulletin in its old source's
    // stacking slot. Keyed live sources normally bypass this branch.
    if (oldWidget.tsunami?.source != widget.tsunami?.source) {
      _gpuSyncGeneration++;
      _gpuUploadedSignature = null;
      _gpuCommitted = false;
      final previous = _activeGpuController;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuGroupId));
      }
    }
    if (oldWidget.source != widget.source ||
        (oldWidget.outlines != null && widget.outlines == null)) {
      _loadData();
    }
    _syncClock();
    _syncGpuOverlay();
  }

  @override
  void dispose() {
    EventAnimationClock.instance.blink2Fps.removeListener(_onGpuBlinkTick);
    _gpuSyncGeneration++;
    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_gpuGroupId));
    }
    _clockLease?.dispose();
    super.dispose();
  }

  void _onGpuBlinkTick() {
    if (!mounted || !_gpuCommitted) return;
    final controller = _activeGpuController;
    if (controller == null || controller.isDisposed) return;
    final tick = EventAnimationClock.instance.blink2Fps.value;
    final visible = _displayable && tick % 6 != 0;
    if (visible == _lastGpuBlinkVisible) return;
    _lastGpuBlinkVisible = visible;
    unawaited(
      controller.updateExistingLayersOnly(_gpuGroupId, (layers) {
        for (final layer in layers) {
          if (layer is ml.LineStyleLayer) {
            layer.opacity = ml.Literal(visible ? 1.0 : 0.0);
          }
        }
      }),
    );
  }

  void _syncClock() {
    if (_displayable) {
      _clockLease ??= EventAnimationClock.instance.acquire();
    } else {
      _clockLease?.dispose();
      _clockLease = null;
    }
  }

  Future<void> _loadData() async {
    if (widget.outlines != null) return;
    if (_loading) return;
    if (widget.source == _lastSource && _topoData != null) return;
    setState(() => _loading = true);

    TopoJsonData? data;
    switch (widget.source) {
      case 'jp':
        data = await TopoJsonLoader.loadJpTsunami();
        break;
    }

    if (mounted) {
      setState(() {
        _topoData = data;
        _loading = false;
        _lastSource = widget.source;
      });
      _syncGpuOverlay();
    }
  }

  List<({List<LatLng> points, Color color})> _collectLines() {
    if ((widget.outlines == null && (_topoData == null || _loading)) ||
        widget.tsunami == null ||
        !_displayable) {
      return const [];
    }
    final warnAreaMap = <String, TsunamiAreaInfo>{};
    for (final area in widget.tsunami!.areas) {
      warnAreaMap[area.name] = area;
    }
    final lines = <({List<LatLng> points, Color color})>[];
    for (final outline in widget.outlines ?? const <TsunamiOutline>[]) {
      if (outline.points.length < 2) continue;
      lines.add((
        points: outline.points,
        color: Color(
          outline.strokeArgb ??
              _tsunamiColors[outline.className] ??
              _tsunamiColors['gray']!,
        ),
      ));
    }
    for (final region
        in widget.outlines != null ? <TopoJsonRegion>[] : _topoData!.regions) {
      final areaInfo = warnAreaMap[region.name];
      if (areaInfo == null || areaInfo.grade == TsunamiGrade.none) continue;
      final color = Color(
        _tsunamiColors[areaInfo.className] ?? _tsunamiColors['gray']!,
      );
      for (final polygonPoints in region.polygons) {
        if (polygonPoints.length < 2) continue;
        lines.add((points: polygonPoints, color: color));
      }
      for (final linePoints in region.lines) {
        if (linePoints.length < 2) continue;
        lines.add((points: linePoints, color: color));
      }
    }
    return lines;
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
      _gpuCommitted = false;
      _gpuSyncGeneration++;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuGroupId));
      }
    }

    if (controller == null) return;

    final lines = _collectLines();
    if (lines.isEmpty) {
      if (_gpuCommitted || _gpuUploadedSignature != null) {
        _gpuUploadedSignature = null;
        _gpuCommitted = false;
        _gpuSyncGeneration++;
        unawaited(controller.removeGroup(_gpuGroupId));
      }
      return;
    }

    final sigBuf = StringBuffer()..write(lines.length);
    for (final line in lines) {
      sigBuf
        ..write('|')
        ..write(line.color.toARGB32())
        ..write(':')
        ..write(line.points.length)
        ..write(':')
        ..write(line.points.first.latitude.toStringAsFixed(3))
        ..write(',')
        ..write(line.points.first.longitude.toStringAsFixed(3));
    }
    final sig = sigBuf.toString();
    if (_gpuUploadedSignature == sig) return;
    _gpuUploadedSignature = sig;
    final generation = ++_gpuSyncGeneration;

    final features = <Map<String, Object?>>[];
    for (final line in lines) {
      final coords = <List<double>>[
        for (final p in line.points)
          if (p.latitude.isFinite && p.longitude.isFinite)
            [p.longitude, p.latitude],
      ];
      if (coords.length < 2) continue;
      features.add({
        'type': 'Feature',
        'geometry': {'type': 'LineString', 'coordinates': coords},
        'properties': {
          'c': VectorBasemapGpuOverlayController.rgbHex(line.color),
        },
      });
    }

    final visible =
        _displayable && EventAnimationClock.instance.blink2Fps.value % 6 != 0;
    _lastGpuBlinkVisible = visible;
    unawaited(
      controller
          .upsertGeoJsonGroup(
            groupId: _gpuGroupId,
            slot: tsunamiCoastSlot(widget.tsunami!.source),
            data: ml.GeoJsonData.json({
              'type': 'FeatureCollection',
              'features': features,
            }),
            buildLayers: (sourceId) => [
              ml.LineStyleLayer(
                id: 'rq_lyr_$_gpuGroupId',
                sourceId: sourceId,
                color: const ml.Expression<Color>.raw(['get', 'c']),
                // Matches strokeWidth = fmZoom.clamp(2.0, 10.0) with mlZoom = fmZoom - 1.
                width: const ml.Expression<num>.raw([
                  'interpolate',
                  ['linear'],
                  ['zoom'],
                  1.0,
                  2.0,
                  9.0,
                  10.0,
                ]),
                opacity: ml.Literal(visible ? 1.0 : 0.0),
                opacityTransition: const ml.StyleTransition(
                  duration: Duration.zero,
                ),
                cap: const ml.Literal(ml.LineCap.round),
                join: const ml.Literal(ml.LineJoin.round),
              ),
            ],
            updateExistingLayers: (layers) {
              for (final layer in layers) {
                if (layer is ml.LineStyleLayer) {
                  layer.opacity = ml.Literal(visible ? 1.0 : 0.0);
                }
              }
            },
          )
          .then((ok) {
            if (!mounted ||
                generation != _gpuSyncGeneration ||
                !identical(controller, _activeGpuController)) {
              return;
            }
            if (ok != _gpuCommitted) {
              setState(() => _gpuCommitted = ok);
            }
          }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if ((widget.outlines == null && (_topoData == null || _loading)) ||
        widget.tsunami == null) {
      return const SizedBox.shrink();
    }

    if (!_displayable) {
      return const SizedBox.shrink();
    }

    if ((VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) ||
        (_gpuCommitted &&
            _activeGpuController != null &&
            !_activeGpuController!.isDisposed)) {
      return const SizedBox.shrink();
    }

    // 6帧闪烁：5帧显示，1帧隐藏
    final zoom = MapInheritedModel.maybeZoomOf(context) ?? 4.0;
    final strokeWidth = zoom.clamp(2.0, 10.0);

    final lines = _collectLines();
    if (lines.isEmpty) return const SizedBox.shrink();

    final polylines = [
      for (final line in lines)
        Polyline(
          points: line.points,
          color: line.color,
          strokeWidth: strokeWidth,
        ),
    ];

    return ValueListenableBuilder<int>(
      valueListenable: EventAnimationClock.instance.blink2Fps,
      child: PolylineLayer(polylines: polylines),
      builder: (context, tick, child) => Opacity(
        opacity: _displayable && tick % 6 != 0 ? 1.0 : 0.0,
        child: child,
      ),
    );
  }

  bool get _displayable => widget.outlines == null
      ? widget.tsunami?.hasCoastalDisplayAt(_now) == true
      : widget.outlines!.isNotEmpty &&
            widget.tsunami?.isDisplayableAt(_now) == true;
}
