import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:maplibre/maplibre.dart' as ml;

import 'nied_resident_station_dots.dart';
import 'station_dot_painter_layer.dart';
import 'station_gpu_overlay_layers.dart';
import 'vector_basemap_gpu_overlays.dart';

typedef CwaSymbolRow = ({
  String key,
  ResidentDotFeature feature,
  GpuBadgeMarker? badge,
});

/// Immutable render values, not mutable upstream station objects. Both native
/// style layers read this one source revision (including replay/withdrawal).
class CwaSymbolFrame {
  CwaSymbolFrame(this.rows)
    : dots = ResidentStationDotSnapshot([for (final row in rows) row.feature]);
  final List<CwaSymbolRow> rows;
  final ResidentStationDotSnapshot dots;
  bool sameLayout(CwaSymbolFrame other) {
    if (!dots.sameTopology(other.dots)) return false;
    for (int i = 0; i < rows.length; i++) {
      final a = rows[i], b = other.rows[i];
      if (a.key != b.key ||
          a.badge?.spriteKey != b.badge?.spriteKey ||
          a.badge?.sortKey != b.badge?.sortKey)
        return false;
    }
    return true;
  }

  Map<String, Object?> geometry(int revision, double dpr) => {
    'type': 'FeatureCollection',
    'features': [
      for (final row in rows)
        {
          'type': 'Feature',
          'id': row.feature.id,
          'geometry': {
            'type': 'Point',
            'coordinates': [
              row.feature.coordinate.longitude,
              row.feature.coordinate.latitude,
            ],
          },
          'properties': {
            'rev': revision,
            ...paintFields(row.feature.dot),
            if (row.badge case final badge?) ...{
              'img': stationBadgeImageId(badge, dpr),
              'sk': badge.sortKey,
            },
          },
        },
    ],
  };
  static Map<String, Object?> paintFields(StationDot? dot) {
    final p = ResidentStationDotSnapshot.paintOf(dot);
    return {'c': p.color, 'bo': p.stroke, 'fo': p.fill};
  }

  Iterable<({int id, Map<String, Object?> state})> paintDelta(
    CwaSymbolFrame before,
    int revision,
  ) sync* {
    // The feature-state table survives GeoJSON replacement. Match the source
    // revision before consulting paint state; always write all paint values on
    // the first update for a row, not a partial mixture of two generations.
    for (var i = 0; i < rows.length; i++) {
      final f = rows[i].feature;
      if (ResidentStationDotSnapshot.paintOf(f.dot) ==
          ResidentStationDotSnapshot.paintOf(before.rows[i].feature.dot))
        continue;
      yield (id: f.id, state: {'rev': revision, ...paintFields(f.dot)});
    }
  }
}

List<ml.StyleLayer> cwaSymbolStyles(String group, String source) {
  List<Object?> prop(String k) => [
    'case',
    [
      '==',
      ['feature-state', 'rev'],
      ['get', 'rev'],
    ],
    ['feature-state', k],
    ['get', k],
  ];
  final circle = buildStationDotCircleStyle(
    id: 'rq_lyr_${group}_circle',
    sourceId: source,
    sizeWithCameraZoom: true,
  );
  final color = ml.Expression<Color>.raw(['to-color', prop('c')]);
  circle.filter = const ml.Expression<bool>.raw([
    '!',
    ['has', 'img'],
  ]);
  circle.color = color;
  circle.strokeColor = color;
  circle.opacity = ml.Expression<num>.raw(['number', prop('fo'), 0]);
  circle.strokeOpacity = ml.Expression<num>.raw(['number', prop('bo'), 0]);
  return [
    circle,
    ml.SymbolStyleLayer(
      id: 'rq_lyr_${group}_badges',
      sourceId: source,
      filter: const ml.Expression<bool>.raw(['has', 'img']),
      iconImage: const ml.Expression<String>.raw(['get', 'img']),
      iconSize: kStationBadgeZoomSizeExpression,
      iconOpacity: const ml.Literal(1.0),
      iconOpacityTransition: const ml.StyleTransition(duration: Duration.zero),
      sortKey: const ml.Expression<num>.raw(['get', 'sk']),
      zOrder: const ml.Literal(ml.SymbolZOrder.source),
      iconAllowOverlap: const ml.Literal(true),
      iconIgnorePlacement: const ml.Literal(true),
      iconPadding: const ml.Literal([0.0]),
      iconAnchor: const ml.Literal(ml.IconAnchor.center),
      iconPitchAlignment: const ml.Literal(ml.IconPitchAlignment.viewport),
      iconRotationAlignment: const ml.Literal(
        ml.IconRotationAlignment.viewport,
      ),
    ),
  ];
}

class CwaStationNativeLayer extends StatefulWidget {
  const CwaStationNativeLayer({super.key, required this.frame});
  final CwaSymbolFrame frame;
  @override
  State<CwaStationNativeLayer> createState() => _CwaStationNativeLayerState();
}

class _CwaStationNativeLayerState extends State<CwaStationNativeLayer> {
  static int _seq = 0;
  final _group = 'cwa_symbols_${++_seq}';
  VectorBasemapGpuOverlayController? _controller;
  CwaSymbolFrame? _committed;
  double _dpr = 1, _previousDpr = 0;
  int _token = 0, _revision = 0;
  bool _busy = false;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final scope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final next =
        scope != null && scope.allowStationDots && !scope.controller.isDisposed
        ? scope.controller
        : null;
    if (!identical(_controller, next)) {
      _clear();
      _controller = next;
    }
    _dpr = ((MediaQuery.devicePixelRatioOf(context) * 2).round() / 2).clamp(
      1.0,
      3.0,
    );
    _request();
  }

  @override
  void didUpdateWidget(covariant CwaStationNativeLayer old) {
    super.didUpdateWidget(old);
    if (!identical(old.frame, widget.frame)) _request();
  }

  void _clear() {
    _token++;
    final old = _controller;
    _controller = null;
    _committed = null;
    if (old != null && !old.isDisposed) unawaited(old.removeGroup(_group));
  }

  @override
  void dispose() {
    _clear();
    super.dispose();
  }

  void _request() {
    _token++;
    if (!_busy && _controller != null) {
      _busy = true;
      unawaited(_run());
    }
  }

  Future<void> _run() async {
    int started = _token;
    try {
      while (mounted && _controller != null) {
        started = _token;
        final c = _controller!,
            frame = widget.frame,
            dpr = _dpr,
            last = _committed;
        bool current() =>
            mounted &&
            started == _token &&
            identical(c, _controller) &&
            !c.isDisposed;
        if (last != null && dpr == _previousDpr && frame.sameLayout(last)) {
          if (!frame.dots.legacyZoomSizedPaintEquivalent(last.dots)) {
            if (!c.setGroupFeatureStates(
              _group,
              frame.paintDelta(last, _revision),
            ))
              throw StateError('CWA dot paint update failed');
            _committed = frame;
          }
        } else {
          final images =
              <
                String,
                FutureOr<({ui.Image image, double pixelRatio, bool sdf})>
                Function()
              >{};
          for (final row in frame.rows) {
            final badge = row.badge;
            if (badge == null) continue;
            final id = stationBadgeImageId(badge, dpr);
            if (!c.hasRegisteredImage(id))
              images.putIfAbsent(
                id,
                () =>
                    () => rasterizeStationBadge(badge, dpr),
              );
          }
          if (images.isNotEmpty && !await c.ensureImages(images)) {
            if (current()) throw StateError('CWA badge atlas upload failed');
          }
          if (!current()) continue;
          final rev = ++_revision;
          final ok = await c.upsertGeoJsonGroup(
            groupId: _group,
            slot: VectorBasemapGpuLayerSlot.stationDots,
            layerSlot: (l) => l is ml.SymbolStyleLayer
                ? VectorBasemapGpuLayerSlot.stationIcons
                : VectorBasemapGpuLayerSlot.stationDots,
            traceLabel: 'cwaDots',
            data: ml.GeoJsonData.json(frame.geometry(rev, dpr)),
            buildLayers: (id) => cwaSymbolStyles(_group, id),
          );
          if (identical(c, _controller) && mounted) {
            if (!ok) {
              _committed = null;
              if (current())
                throw StateError('CWA paired source update failed');
            } else {
              _committed = frame;
              _previousDpr = dpr;
            }
          }
        }
        if (current()) break;
      }
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'RhythmQuake CWA renderer',
        ),
      );
    } finally {
      _busy = false;
      if (mounted && _controller != null && started != _token) _request();
    }
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
