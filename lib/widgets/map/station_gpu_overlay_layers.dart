import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import 'vector_basemap_gpu_overlays.dart';

/// High-resolution logical size for circular numeric station badges when zoomed
/// in closely. Sprites are rasterized at this size (`* dpr`) and scaled down at
/// overview zooms via [kStationBadgeZoomSizeExpression] so digits stay sharp
/// from zoom 4 (`14dp`) through zoom 12+ (`24dp`).
const double kStationBadgeBaseLogicalSize = 14.0;
const double kStationBadgeMaxLogicalSize = 24.0;
const double kStationBadgeSpriteScale =
    kStationBadgeMaxLogicalSize / kStationBadgeBaseLogicalSize;

/// Native MapLibre zoom expression scaling numeric station badges smoothly from
/// `14dp` (at overview `fmZoom <= 7` / `mlZoom <= 6`) up to `24dp` (at close
/// `fmZoom >= 12.5` / `mlZoom >= 11.5`).
const ml.Expression<num> kStationBadgeZoomSizeExpression =
    ml.Expression<num>.raw([
      'interpolate',
      ['linear'],
      ['zoom'],
      6.0,
      kStationBadgeBaseLogicalSize / kStationBadgeMaxLogicalSize,
      11.5,
      1.0,
    ]);

/// Descriptor for a single icon/badge marker rendered natively inside MapLibre
/// GPU (`SymbolStyleLayer`) when the GPU vector basemap is active.
class GpuBadgeMarker {
  const GpuBadgeMarker({
    required this.coordinate,
    required this.spriteKey,
    required this.logicalSize,
    required this.paintSprite,
    this.sortKey = 0,
    this.iconScale = 1.0,
  });

  final LatLng coordinate;
  final String spriteKey;
  final Size logicalSize;
  final void Function(Canvas canvas, Size size) paintSprite;
  final double sortKey;
  final double iconScale;
}

String stationBadgeImageId(GpuBadgeMarker marker,double dpr) => '${marker.spriteKey}@${dpr.toStringAsFixed(1)}';
({ui.Image image,double pixelRatio,bool sdf}) rasterizeStationBadge(GpuBadgeMarker marker,double dpr) {
  final size=marker.logicalSize;
  final recorder=ui.PictureRecorder();
  final canvas=Canvas(recorder)..scale(dpr,dpr);
  marker.paintSprite(canvas,size);
  final picture=recorder.endRecording();
  try { return (image:picture.toImageSync(math.max(1,(size.width*dpr).ceil()), math.max(1,(size.height*dpr).ceil())),pixelRatio:dpr,sdf:false); }
  finally { picture.dispose(); }
}

/// Renders [markers] into a MapLibre GPU `SymbolStyleLayer` so icons stay
/// frame-locked (`0 px` drift) with the GPU vector basemap during fast/large
/// pans and zooms. Falls back to [fallbackBuilder] on CPU Canvas, online tiles,
/// or tests where no [VectorBasemapGpuOverlayScope] is present.
class GpuBadgeMarkerLayer extends StatefulWidget {
  const GpuBadgeMarkerLayer({
    super.key,
    required this.markers,
    required this.fallbackBuilder,
    this.slot = VectorBasemapGpuLayerSlot.stationIcons,
    this.traceLabel,
    this.iconSizeExpression,
    this.allowOverlap = true,
    this.iconPadding = 0.0,
    this.visible = true,
    this.blinkListenable,
  });

  final List<GpuBadgeMarker> markers;
  final WidgetBuilder fallbackBuilder;
  final VectorBasemapGpuLayerSlot slot;
  final String? traceLabel;

  /// Optional MapLibre expression overriding per-feature `'s'` icon-size (e.g.
  /// zoom-interpolated SeisJS badges).
  final ml.Expression<num>? iconSizeExpression;

  /// Whether overlapping icons are all displayed (`true` for station icons and
  /// epicenters; `false` for collision-decluttered region value badges).
  final bool allowOverlap;

  /// Extra collision padding in logical pixels when [allowOverlap] is `false`.
  final double iconPadding;

  /// Static visibility flag (toggles GPU `iconOpacity` without re-uploading).
  final bool visible;

  /// Optional blink listenable toggling GPU `iconOpacity` in-place.
  final ValueListenable<bool>? blinkListenable;

  @override
  State<GpuBadgeMarkerLayer> createState() => _GpuBadgeMarkerLayerState();
}

class _GpuBadgeMarkerLayerState extends State<GpuBadgeMarkerLayer> {
  static int _nextGroupSeq = 0;

  late final String _groupId = 'sbadges_${++_nextGroupSeq}';
  VectorBasemapGpuOverlayController? _activeController;
  List<GpuBadgeMarker>? _uploadedMarkers;
  double? _uploadedDpr;
  String? _uploadedExprKey;
  bool? _uploadedVisible;
  bool _gpuCommitted = false;
  bool _gpuFailed = false;
  int _syncGeneration = 0;

  bool get _effectiveVisible =>
      widget.visible && (widget.blinkListenable?.value ?? true);

  @override
  void initState() {
    super.initState();
    widget.blinkListenable?.addListener(_onBlinkChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuOverlay();
  }

  @override
  void didUpdateWidget(covariant GpuBadgeMarkerLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.blinkListenable, widget.blinkListenable)) {
      oldWidget.blinkListenable?.removeListener(_onBlinkChanged);
      widget.blinkListenable?.addListener(_onBlinkChanged);
    }
    _syncGpuOverlay();
  }

  @override
  void dispose() {
    widget.blinkListenable?.removeListener(_onBlinkChanged);
    _syncGeneration++;
    final controller = _activeController;
    _activeController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_groupId));
    }
    super.dispose();
  }

  void _onBlinkChanged() {
    if (!mounted) return;
    _syncGpuVisibility();
  }

  void _syncGpuVisibility() {
    final controller = _activeController;
    final visible = _effectiveVisible;
    if (!_gpuCommitted ||
        controller == null ||
        controller.isDisposed ||
        _uploadedVisible == visible) {
      return;
    }
    _uploadedVisible = visible;
    unawaited(
      controller.updateExistingLayersOnly(_groupId, (layers) {
        _applyGpuVisibility(layers);
      }),
    );
  }

  void _applyGpuVisibility(List<ml.StyleLayer> layers) {
    final visible = _effectiveVisible;
    for (final layer in layers) {
      if (layer is ml.SymbolStyleLayer) {
        layer.iconOpacity = ml.Literal(visible ? 1.0 : 0.0);
      }
    }
  }

  bool _sameMarkers(List<GpuBadgeMarker>? prev, List<GpuBadgeMarker> next) {
    if (prev == null || prev.length != next.length) return false;
    if (identical(prev, next)) return true;
    for (var i = 0; i < next.length; i++) {
      final a = prev[i];
      final b = next[i];
      if (a.coordinate != b.coordinate ||
          a.spriteKey != b.spriteKey ||
          a.sortKey != b.sortKey ||
          a.iconScale != b.iconScale) {
        return false;
      }
    }
    return true;
  }

  void _syncGpuOverlay() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final slotAllowed =
        widget.slot != VectorBasemapGpuLayerSlot.stationIcons ||
        (gpuScope?.allowStationDots ?? false);
    final controller =
        gpuScope != null && slotAllowed && !gpuScope.controller.isDisposed
        ? gpuScope.controller
        : null;

    if (!identical(controller, _activeController)) {
      final previous = _activeController;
      _activeController = controller;
      _uploadedMarkers = null;
      _uploadedDpr = null;
      _uploadedExprKey = null;
      _uploadedVisible = null;
      _syncGeneration++;
      _gpuCommitted = false;
      _gpuFailed = false;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_groupId));
      }
    }

    if (controller == null) return;

    final markers = widget.markers;
    if (markers.isEmpty) {
      if (_uploadedMarkers != null && _uploadedMarkers!.isEmpty) return;
      if (_gpuCommitted) {
        // Keep the mounted GPU source/layer alive and clear its features in-place
        // so 0 -> 1 -> 0 badge transitions never rebuild layers or flash fallback.
        _uploadedMarkers = const [];
        _syncGeneration++;
        unawaited(
          controller.upsertGeoJsonGroup(
            groupId: _groupId,
            traceLabel: widget.traceLabel,
            slot: widget.slot,
            data: const ml.GeoJsonData.json({
              'type': 'FeatureCollection',
              'features': <Object?>[],
            }),
            buildLayers: (_) => const [],
          ),
        );
      } else if (_uploadedMarkers != null) {
        _uploadedMarkers = null;
        _uploadedExprKey = null;
        _uploadedVisible = null;
        _syncGeneration++;
        unawaited(controller.removeGroup(_groupId));
      }
      return;
    }

    final dpr = (MediaQuery.devicePixelRatioOf(context) * 2).round() / 2;
    final clampedDpr = dpr.clamp(1.0, 3.0);
    final exprKey = widget.iconSizeExpression?.toString() ?? 'prop_s';
    final dataUnchanged =
        _uploadedDpr == clampedDpr &&
        _uploadedExprKey == exprKey &&
        _sameMarkers(_uploadedMarkers, markers);
    if (dataUnchanged) {
      _syncGpuVisibility();
      return;
    }

    final rebuildLayers =
        _uploadedExprKey != null && _uploadedExprKey != exprKey;
    final uploadMarkers = List<GpuBadgeMarker>.of(markers, growable: false);
    _uploadedMarkers = uploadMarkers;
    _uploadedDpr = clampedDpr;
    _uploadedExprKey = exprKey;
    _uploadedVisible = null;
    final generation = ++_syncGeneration;

    final imageBuilders =
        <
          String,
          FutureOr<({ui.Image image, double pixelRatio, bool sdf})> Function()
        >{};
    final features = <Map<String, Object?>>[];

    for (final marker in uploadMarkers) {
      final lat = marker.coordinate.latitude;
      final lon = marker.coordinate.longitude;
      if (!lat.isFinite || !lon.isFinite) continue;
      final imageId = stationBadgeImageId(marker, clampedDpr);
      if (!controller.hasRegisteredImage(imageId) &&
          !imageBuilders.containsKey(imageId)) {
        imageBuilders[imageId] = () => rasterizeStationBadge(marker, clampedDpr);
      }
      features.add({
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [lon, lat],
        },
        'properties': {
          'img': imageId,
          'sk': marker.sortKey,
          's': marker.iconScale,
        },
      });
    }
    final geoJson = {'type': 'FeatureCollection', 'features': features};
    final sizeExpr =
        widget.iconSizeExpression ?? const ml.Expression<num>.raw(['get', 's']);

    unawaited(
      Future<bool>(() async {
        if (imageBuilders.isNotEmpty) {
          final imagesOk = await controller.ensureImages(imageBuilders);
          if (!imagesOk) return false;
        }
        return controller.upsertGeoJsonGroup(
          groupId: _groupId,
          traceLabel: widget.traceLabel,
          slot: widget.slot,
          data: ml.GeoJsonData.json(geoJson),
          rebuildLayers: rebuildLayers,
          buildLayers: (sourceId) => [
            ml.SymbolStyleLayer(
              id: 'rq_lyr_$_groupId',
              sourceId: sourceId,
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconSize: sizeExpr,
              iconOpacity: ml.Literal(_effectiveVisible ? 1.0 : 0.0),
              iconOpacityTransition: const ml.StyleTransition(
                duration: Duration.zero,
              ),
              sortKey: const ml.Expression<num>.raw(['get', 'sk']),
              zOrder: const ml.Literal(ml.SymbolZOrder.source),
              iconAllowOverlap: ml.Literal(widget.allowOverlap),
              iconIgnorePlacement: ml.Literal(widget.allowOverlap),
              iconPadding: ml.Literal([widget.iconPadding]),
              iconAnchor: const ml.Literal(ml.IconAnchor.center),
              iconPitchAlignment: const ml.Literal(
                ml.IconPitchAlignment.viewport,
              ),
              iconRotationAlignment: const ml.Literal(
                ml.IconRotationAlignment.viewport,
              ),
            ),
          ],
        );
      }).then((ok) {
        if (!mounted ||
            generation != _syncGeneration ||
            !identical(controller, _activeController)) {
          return;
        }
        final failed = !ok;
        if (failed) _uploadedMarkers = null;
        if (ok != _gpuCommitted || failed != _gpuFailed) {
          setState(() {
            _gpuCommitted = ok;
            _gpuFailed = failed;
          });
        }
        if (ok) {
          _uploadedVisible = null;
          _syncGpuVisibility();
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.markers.isEmpty) return const SizedBox.shrink();
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }
    return widget.fallbackBuilder(context);
  }
}

/// Descriptor for one closed detection-grid box outline.
class GpuDetectionGridCell {
  const GpuDetectionGridCell({
    required this.points,
    required this.color,
    this.strokeWidth = 2.0,
  });

  final List<LatLng> points;
  final Color color;
  final double strokeWidth;
}

/// Renders station detection-grid outlines natively in MapLibre GPU
/// (`LineStyleLayer`) and toggles blink opacity in-place without re-uploading
/// GeoJSON. Falls back to [fallbackBuilder] when GPU basemap is inactive.
class GpuDetectionGridLayer extends StatefulWidget {
  const GpuDetectionGridLayer({
    super.key,
    required this.cells,
    required this.blinkOn,
    required this.fallbackBuilder,
    this.blinkListenable,
    this.visibleOpacity = 0.8,
  });

  final List<GpuDetectionGridCell> cells;
  final bool blinkOn;
  final ValueListenable<bool>? blinkListenable;
  final double visibleOpacity;
  final WidgetBuilder fallbackBuilder;

  @override
  State<GpuDetectionGridLayer> createState() => _GpuDetectionGridLayerState();
}

class _GpuDetectionGridLayerState extends State<GpuDetectionGridLayer> {
  static int _nextGroupSeq = 0;

  late final String _groupId = 'sgrid_${++_nextGroupSeq}';
  VectorBasemapGpuOverlayController? _activeController;
  List<GpuDetectionGridCell>? _uploadedCells;
  bool? _uploadedBlinkOn;
  double? _uploadedOpacity;
  bool _gpuCommitted = false;
  int _syncGeneration = 0;

  bool get _effectiveBlinkOn => widget.blinkListenable?.value ?? widget.blinkOn;

  @override
  void initState() {
    super.initState();
    widget.blinkListenable?.addListener(_onBlinkChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuOverlay();
  }

  @override
  void didUpdateWidget(covariant GpuDetectionGridLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.blinkListenable, widget.blinkListenable)) {
      oldWidget.blinkListenable?.removeListener(_onBlinkChanged);
      widget.blinkListenable?.addListener(_onBlinkChanged);
    }
    _syncGpuOverlay();
  }

  @override
  void dispose() {
    widget.blinkListenable?.removeListener(_onBlinkChanged);
    _syncGeneration++;
    final controller = _activeController;
    _activeController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_groupId));
    }
    super.dispose();
  }

  void _onBlinkChanged() {
    if (!mounted) return;
    if (_gpuCommitted &&
        _activeController != null &&
        !_activeController!.isDisposed) {
      _syncGpuOverlay();
    } else if (widget.cells.isNotEmpty) {
      setState(() {});
    }
  }

  bool _sameCells(
    List<GpuDetectionGridCell>? prev,
    List<GpuDetectionGridCell> next,
  ) {
    if (prev == null || prev.length != next.length) return false;
    if (identical(prev, next)) return true;
    for (var i = 0; i < next.length; i++) {
      final a = prev[i];
      final b = next[i];
      if (a.color != b.color ||
          a.strokeWidth != b.strokeWidth ||
          a.points.length != b.points.length) {
        return false;
      }
      for (var j = 0; j < a.points.length; j++) {
        if (a.points[j] != b.points[j]) return false;
      }
    }
    return true;
  }

  void _syncGpuOverlay() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller =
        gpuScope != null &&
            gpuScope.allowStationDots &&
            !gpuScope.controller.isDisposed
        ? gpuScope.controller
        : null;

    if (!identical(controller, _activeController)) {
      final previous = _activeController;
      _activeController = controller;
      _uploadedCells = null;
      _uploadedBlinkOn = null;
      _uploadedOpacity = null;
      _syncGeneration++;
      _gpuCommitted = false;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_groupId));
      }
    }

    if (controller == null) return;

    final cells = widget.cells;
    if (cells.isEmpty) {
      if (_gpuCommitted || _uploadedCells != null) {
        _uploadedCells = null;
        _uploadedBlinkOn = null;
        _uploadedOpacity = null;
        _syncGeneration++;
        _gpuCommitted = false;
        unawaited(controller.removeGroup(_groupId));
      }
      return;
    }

    final blinkOn = _effectiveBlinkOn;
    final opacity = blinkOn ? widget.visibleOpacity.clamp(0.0, 1.0) : 0.0;
    final cellsUnchanged = _sameCells(_uploadedCells, cells);
    if (cellsUnchanged &&
        _uploadedBlinkOn == blinkOn &&
        _uploadedOpacity == widget.visibleOpacity) {
      return;
    }

    if (cellsUnchanged && _gpuCommitted) {
      _uploadedBlinkOn = blinkOn;
      _uploadedOpacity = widget.visibleOpacity;
      unawaited(
        controller.updateExistingLayersOnly(_groupId, (layers) {
          for (final layer in layers) {
            if (layer is ml.LineStyleLayer) {
              layer.opacity = ml.Literal(opacity);
            }
          }
        }),
      );
      return;
    }

    final uploadCells = List<GpuDetectionGridCell>.of(cells, growable: false);
    _uploadedCells = uploadCells;
    _uploadedBlinkOn = blinkOn;
    _uploadedOpacity = widget.visibleOpacity;
    final generation = ++_syncGeneration;

    final features = <Map<String, Object?>>[];
    for (final cell in uploadCells) {
      if (cell.points.length < 3) continue;
      final coords = <List<double>>[];
      for (final point in cell.points) {
        if (!point.latitude.isFinite || !point.longitude.isFinite) continue;
        coords.add([point.longitude, point.latitude]);
      }
      if (coords.length < 3) continue;
      coords.add(coords.first);
      features.add({
        'type': 'Feature',
        'geometry': {'type': 'LineString', 'coordinates': coords},
        'properties': {
          'c': VectorBasemapGpuOverlayController.rgbHex(cell.color),
          'w': cell.strokeWidth,
        },
      });
    }

    final geoJson = {'type': 'FeatureCollection', 'features': features};
    unawaited(
      controller
          .upsertGeoJsonGroup(
            groupId: _groupId,
            slot: VectorBasemapGpuLayerSlot.detectionGrids,
            data: ml.GeoJsonData.json(geoJson),
            buildLayers: (sourceId) => [
              ml.LineStyleLayer(
                id: 'rq_lyr_$_groupId',
                sourceId: sourceId,
                color: const ml.Expression<Color>.raw(['get', 'c']),
                width: const ml.Expression<num>.raw(['get', 'w']),
                opacity: ml.Literal(opacity),
                opacityTransition: const ml.StyleTransition(
                  duration: Duration.zero,
                ),
                join: const ml.Literal(ml.LineJoin.miter),
              ),
            ],
            updateExistingLayers: (layers) {
              for (final layer in layers) {
                if (layer is ml.LineStyleLayer) {
                  layer.opacity = ml.Literal(opacity);
                }
              }
            },
          )
          .then((ok) {
            if (!mounted ||
                generation != _syncGeneration ||
                !identical(controller, _activeController)) {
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
    if (widget.cells.isEmpty) return const SizedBox.shrink();
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }
    return widget.fallbackBuilder(context);
  }
}

/// Paints a circular numeric intensity badge matching the Flutter widget
/// styling (`KmaIntensityLayer`, `NiedIntensityLayer`, `CwaStationLayer`,
/// `PAlertStationLayer`, `SnetLayer`, `JmaLpgmStationLayer`).
void paintCircularStationBadge(
  Canvas canvas,
  Size size, {
  required Color fillColor,
  required Color borderColor,
  required double borderWidth,
  required String label,
  required Color textColor,
  required double fontSize,
  FontWeight fontWeight = FontWeight.bold,
}) {
  final center = Offset(size.width / 2, size.height / 2);
  final radius = math.min(size.width, size.height) / 2;
  canvas.drawCircle(
    center,
    radius,
    Paint()
      ..color = fillColor
      ..style = PaintingStyle.fill
      ..isAntiAlias = true,
  );
  if (borderWidth > 0 && borderColor.a > 0) {
    canvas.drawCircle(
      center,
      math.max(0.5, radius - borderWidth / 2),
      Paint()
        ..color = borderColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = borderWidth
        ..isAntiAlias = true,
    );
  }
  _paintCenteredFittedText(
    canvas,
    size,
    label: label,
    textColor: textColor,
    fontSize: fontSize,
    fontWeight: fontWeight,
    inset: borderWidth + 1.0,
  );
}

/// Paints a rounded-square numeric intensity badge matching `SeisJsLayer`.
void paintRoundedRectStationBadge(
  Canvas canvas,
  Size size, {
  required Color fillColor,
  required Color borderColor,
  required double borderWidth,
  required double cornerRadius,
  required String label,
  required Color textColor,
  required double fontSize,
  double horizontalPadding = 1.0,
}) {
  final rect = Offset.zero & size;
  final rrect = RRect.fromRectAndRadius(rect, Radius.circular(cornerRadius));
  canvas.drawRRect(
    rrect,
    Paint()
      ..color = fillColor
      ..style = PaintingStyle.fill
      ..isAntiAlias = true,
  );
  if (borderWidth > 0 && borderColor.a > 0) {
    final insetRect = rect.deflate(borderWidth / 2);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        insetRect,
        Radius.circular(math.max(0.0, cornerRadius - borderWidth / 2)),
      ),
      Paint()
        ..color = borderColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = borderWidth
        ..isAntiAlias = true,
    );
  }
  _paintCenteredFittedText(
    canvas,
    size,
    label: label,
    textColor: textColor,
    fontSize: fontSize,
    fontWeight: FontWeight.bold,
    inset: borderWidth + horizontalPadding,
  );
}

void _paintCenteredFittedText(
  Canvas canvas,
  Size size, {
  required String label,
  required Color textColor,
  required double fontSize,
  required FontWeight fontWeight,
  required double inset,
}) {
  if (label.isEmpty) return;
  final tp = TextPainter(
    text: TextSpan(
      text: label,
      style: TextStyle(
        color: textColor,
        fontSize: fontSize,
        fontWeight: fontWeight,
        height: 1.0,
      ),
    ),
    textAlign: TextAlign.center,
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  final availW = math.max(1.0, size.width - inset * 2);
  final availH = math.max(1.0, size.height - inset * 2);
  final scale = math.min(
    1.0,
    math.min(
      availW / math.max(1.0, tp.width),
      availH / math.max(1.0, tp.height),
    ),
  );
  canvas.save();
  canvas.translate(size.width / 2, size.height / 2);
  if (scale < 1.0) canvas.scale(scale, scale);
  tp.paint(canvas, Offset(-tp.width / 2, -tp.height / 2));
  canvas.restore();
  tp.dispose();
}
