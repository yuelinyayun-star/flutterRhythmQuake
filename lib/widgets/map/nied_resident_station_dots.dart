import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../services/debug/map_drag_trace.dart';
import '../../services/debug/runtime_rendering_probe.dart';
import 'station_dot_painter_layer.dart';
import 'vector_basemap_gpu_overlays.dart';

bool get niedResidentDotsEnabled =>
    RuntimeRenderingProbe.mapBisectEnabled &&
    RuntimeRenderingProbe.niedResidentDots.value &&
    !kIsWeb &&
    defaultTargetPlatform == TargetPlatform.android;

typedef ResidentDotFeature = ({int id, LatLng coordinate, StationDot? dot});
typedef ResidentDotPaint = ({String color, double fill, double stroke});
typedef NiedDotFeature = ResidentDotFeature;
typedef NiedResidentSnapshot = ResidentStationDotSnapshot;

enum ResidentDotSource {
  nied(
    'nied',
    'niedDots',
    'RQ/niedDots.resident',
    'RQ/niedDots.delta',
    'RQ/niedDots.fallback',
  ),
  cwa(
    'cwa',
    'cwaDots',
    'RQ/cwaDots.resident',
    'RQ/cwaDots.delta',
    'RQ/cwaDots.fallback',
  );

  const ResidentDotSource(
    this.prefix,
    this.geoJsonTraceLabel,
    this.residentTrace,
    this.deltaTrace,
    this.fallbackTrace,
  );
  final String prefix;
  final String geoJsonTraceLabel;
  final String residentTrace, deltaTrace, fallbackTrace;
}

const _hidden = (color: '#000000', fill: 0.0, stroke: 0.0);

/// One point per physical station. A badge-eligible point remains resident
/// but draws no circle. Badge sprites and their ordering are managed separately.
class ResidentStationDotSnapshot {
  ResidentStationDotSnapshot(List<ResidentDotFeature> features)
    : features = List.unmodifiable(features),
      valid = _isValid(features);

  final List<ResidentDotFeature> features;
  final bool valid;

  static bool _isValid(List<ResidentDotFeature> features) {
    final ids = <int>{};
    return features.isNotEmpty &&
        features.every(
          (f) =>
              f.id >= 0 &&
              f.id <= 9007199254740991 &&
              f.coordinate.latitude.isFinite &&
              f.coordinate.longitude.isFinite &&
              ids.add(f.id) &&
              (f.dot == null || f.dot!.coordinate == f.coordinate),
        );
  }

  bool sameTopology(ResidentStationDotSnapshot next) {
    if (features.length != next.features.length) return false;
    for (var i = 0; i < features.length; i++) {
      final a = features[i], b = next.features[i];
      if (a.id != b.id || a.coordinate != b.coordinate) return false;
    }
    return true;
  }

  static ResidentDotPaint paintOf(StationDot? dot) => dot == null
      ? _hidden
      : (
          color: VectorBasemapGpuOverlayController.rgbHex(dot.color),
          fill: dot.fillOpacity.clamp(0.0, 1.0),
          stroke: dot.borderOpacity.clamp(0.0, 1.0),
        );

  static Map<String, Object?> _properties(ResidentDotPaint paint) => {
    'c': paint.color,
    'fo': paint.fill,
    'bo': paint.stroke,
  };

  static bool _paintUnchanged(StationDot? a, StationDot? b) =>
      identical(a, b) ||
      (a != null &&
          b != null &&
          a.color == b.color &&
          a.fillOpacity == b.fillOpacity &&
          a.borderOpacity == b.borderOpacity);

  /// Call only with an identical topology. No geometry or untouched stations
  /// cross the native boundary on a routine observation update.
  Iterable<({int id, Map<String, Object?> state})> diff(
    ResidentStationDotSnapshot before,
  ) sync* {
    for (var i = 0; i < features.length; i++) {
      final current = features[i];
      final previous = before.features[i].dot;
      if (_paintUnchanged(previous, current.dot)) continue;
      final oldPaint = paintOf(previous);
      final newPaint = paintOf(current.dot);
      if (oldPaint == newPaint) continue;
      yield (
        id: current.id,
        state: {
          if (newPaint.color != oldPaint.color) 'c': newPaint.color,
          if (newPaint.fill != oldPaint.fill) 'fo': newPaint.fill,
          if (newPaint.stroke != oldPaint.stroke) 'bo': newPaint.stroke,
        },
      );
    }
  }

  /// Preserve the legacy zoom-sized GPU upload suppression exactly. The
  /// previous value must be the last paint actually submitted, not the last
  /// observed fractional zoom; otherwise small steps never accumulate.
  bool legacyZoomSizedPaintEquivalent(ResidentStationDotSnapshot before) {
    if (!sameTopology(before)) return false;
    for (var i = 0; i < features.length; i++) {
      final a = features[i].dot;
      final b = before.features[i].dot;
      if (identical(a, b)) continue;
      if (a == null ||
          b == null ||
          a.color != b.color ||
          (a.fillOpacity - b.fillOpacity).abs() > 0.04 ||
          (a.borderOpacity - b.borderOpacity).abs() > 0.08) {
        return false;
      }
    }
    return true;
  }

  Map<String, Object?> toGeoJson() => {
    'type': 'FeatureCollection',
    'features': [
      for (final f in features)
        {
          'id': f.id,
          'type': 'Feature',
          'geometry': {
            'type': 'Point',
            'coordinates': [f.coordinate.longitude, f.coordinate.latitude],
          },
          'properties': _properties(paintOf(f.dot)),
        },
    ],
  };
}

class NiedResidentStationDotLayer extends ResidentStationDotLayer {
  const NiedResidentStationDotLayer({
    required super.snapshot,
    required super.fallback,
    super.key,
  }) : super(source: ResidentDotSource.nied);
}

class ResidentStationDotLayer extends StatefulWidget {
  const ResidentStationDotLayer({
    required this.source,
    required this.snapshot,
    required this.fallback,
    this.preserveLegacyZoomAlpha = false,
    super.key,
  });

  final ResidentDotSource source;
  final ResidentStationDotSnapshot snapshot;
  final Widget fallback;
  final bool preserveLegacyZoomAlpha;

  @override
  State<ResidentStationDotLayer> createState() =>
      _ResidentStationDotLayerState();
}

class _ResidentStationDotLayerState extends State<ResidentStationDotLayer> {
  static int _next = 0;
  late final String _group = '${widget.source.prefix}_resident_dots_${++_next}';
  VectorBasemapGpuOverlayController? _controller;
  ResidentStationDotSnapshot? _resident;
  int _epoch = 0;
  bool _installing = false, _failed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final next =
        scope != null && scope.allowStationDots && !scope.controller.isDisposed
        ? scope.controller
        : null;
    if (!identical(_controller, next)) {
      _detach();
      _controller = next;
      _failed = false;
    }
    _sync();
  }

  @override
  void didUpdateWidget(covariant ResidentStationDotLayer old) {
    super.didUpdateWidget(old);
    _sync();
  }

  @override
  void dispose() {
    _detach();
    super.dispose();
  }

  void _detach() {
    final old = _controller;
    if (old != null && !old.isDisposed) unawaited(old.removeGroup(_group));
    _controller = null;
    _resident = null;
    _installing = false;
    _epoch++;
  }

  void _sync() {
    final controller = _controller;
    if (controller == null || controller.isDisposed || _failed) return;
    if (!widget.snapshot.valid) {
      _detach();
      _controller = controller;
      return;
    }
    if (_installing) return;
    final desired = widget.snapshot;
    final resident = _resident;
    if (identical(resident, desired)) return;
    if (resident != null && resident.sameTopology(desired)) {
      if (widget.preserveLegacyZoomAlpha &&
          desired.legacyZoomSizedPaintEquivalent(resident)) {
        return;
      }
      if (MapDragTrace.measure(
        widget.source.deltaTrace,
        () => controller.setGroupFeatureStates(_group, desired.diff(resident)),
      )) {
        _resident = desired;
      } else {
        _detach();
        _controller = controller;
        _failed = true;
        MapDragTrace.mark(widget.source.fallbackTrace);
      }
      return;
    }
    _installing = true;
    final turn = ++_epoch;
    unawaited(
      controller
          .upsertGeoJsonGroup(
            groupId: _group,
            traceLabel: widget.source.geoJsonTraceLabel,
            slot: VectorBasemapGpuLayerSlot.stationDots,
            data: ml.GeoJsonData.json(desired.toGeoJson()),
            rebuildLayers: true,
            buildLayers: (sourceId) => [
              buildStationDotCircleStyle(
                id: 'rq_lyr_$_group',
                sourceId: sourceId,
                sizeWithCameraZoom: true,
                residentPaint: true,
              ),
            ],
          )
          .then((ok) {
            if (!mounted || turn != _epoch || controller.isDisposed) return;
            setState(() {
              _installing = false;
              _failed = !ok;
              _resident = ok ? desired : null;
              // A frame or zoom may have changed while the source was loading.
              // Commit that latest snapshot before advertising the resident layer.
              if (ok) {
                _sync();
                if (_resident != null && !_failed) {
                  MapDragTrace.mark(widget.source.residentTrace);
                }
              } else {
                MapDragTrace.mark(widget.source.fallbackTrace);
              }
            });
          }),
    );
  }

  @override
  Widget build(BuildContext context) =>
      _resident != null || (_installing && !_failed)
      ? const SizedBox.shrink()
      : widget.fallback;
}
