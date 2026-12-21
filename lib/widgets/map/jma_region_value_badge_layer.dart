import 'dart:async';
import 'dart:collection';
import 'dart:ui' as ui;
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:maplibre/maplibre.dart' as ml;

import 'station_gpu_overlay_layers.dart';
import 'vector_basemap_gpu_overlays.dart';

/// Minimum desktop-equivalent stage scale so compact/portrait mobile viewports
/// render region intensity badges at the same visual proportion relative to the
/// map and epicenter markers as desktop (~1584x850 has rawScale ~2.36).
const double kJmaRegionValueBadgeMinScreenScale = 2.2;

/// SREV's h-region stamp: 200-unit square at
/// 1.1 * screenScale * (4 + sqrt(mapScale)) percent. Its Mercator map has
/// 3600 units per world and the reference stage is 480 x 360. Only this badge
/// scale is adapted; no camera/fill/station rules are inherited from SREV.
double jmaRegionValueBadgeEdge(double worldWidth, Size viewport) {
  final rawScale = math.min(viewport.width / 480, viewport.height / 360);
  if (rawScale <= 0) return 0;
  final screenScale = math.max(rawScale, kJmaRegionValueBadgeMinScreenScale);
  final mapScale = worldWidth / (3600 * screenScale);
  return 2.2 * screenScale * (4 + math.sqrt(math.max(0, mapScale)));
}

Color jmaRegionValueBadgeForeground(Color regionColor) =>
    jmaRegionValueBadgeColor(regionColor).computeLuminance() > .45
    ? const Color(0xFF151B22)
    : const Color(0xFFF8FAFC);

/// A small same-hue lift keeps the badge clear on the subdued map fill.
/// Transparency is separate from lightness; no black/gray overlay is used.
Color jmaRegionValueBadgeColor(Color regionColor) {
  final hsl = HSLColor.fromColor(regionColor.withValues(alpha: 1));
  return hsl
      .withLightness((hsl.lightness + .035).clamp(0, 1))
      .toColor()
      .withValues(alpha: .86);
}

/// Normalized visible outlines from the bundled MPLUSRounded1c-Bold font
/// (1000 units/em). In particular, 1's ink center differs from its advance
/// center. Use the visible glyph, not its text line box, for optical alignment.
Rect jmaRegionValueInkBounds(TextPainter painter, String value) {
  const outlines = <String, Rect>{
    '0': Rect.fromLTRB(.040, -.740, .600, .010),
    '1': Rect.fromLTRB(.103, -.730, .443, .000),
    '2': Rect.fromLTRB(.082, -.740, .562, .000),
    '3': Rect.fromLTRB(.080, -.730, .558, .010),
    '4': Rect.fromLTRB(.013, -.730, .590, .000),
    '5': Rect.fromLTRB(.091, -.730, .569, .010),
    '6': Rect.fromLTRB(.050, -.740, .597, .010),
    '7': Rect.fromLTRB(.075, -.730, .572, .000),
    '+': Rect.fromLTRB(.074, -.580, .660, .000),
    '-': Rect.fromLTRB(.074, -.343, .408, -.237),
    '−': Rect.fromLTRB(.074, -.343, .660, -.237),
  };
  final outline = outlines[value.substring(0, 1)];
  if (outline == null) return Offset.zero & painter.size;
  final fontSize = painter.text!.style!.fontSize!;
  // Include line-height leading and Skia's snapped painted baseline; verified
  // against the bundled font's rendered alpha bounds, rather than a visual nudge.
  final baseline = painter.computeLineMetrics().first.baseline.ceilToDouble();
  var ink = Rect.fromLTRB(
    outline.left * fontSize,
    baseline + outline.top * fontSize,
    outline.right * fontSize,
    baseline + outline.bottom * fontSize,
  );
  if (value.length > 1) {
    for (final box in painter.getBoxesForSelection(
      TextSelection(baseOffset: 1, extentOffset: value.length),
    )) {
      ink = ink.expandToInclude(box.toRect());
    }
  }
  return ink;
}

Offset jmaRegionValueOpticalCenter(
  TextPainter painter,
  String value,
  Rect ink,
) {
  if (value == '1') {
    // The bundled glyph's main vertical stem spans x=300..443 / 1000 em.
    // Its top flag extends left to 103, so the full outline center is unsuitable.
    final fontSize = painter.text!.style!.fontSize!;
    final stemMidpoint = (.300 + .443) * fontSize / 2;
    // At the design size, font rasterization puts the straight stem slightly
    // left of its outline midpoint. Keep its two painted sides balanced rather
    // than including the flag in the centering calculation.
    return Offset(stemMidpoint - fontSize * .005, ink.center.dy);
  }
  return ink.center;
}

/// The main digit stays centered; its top-right symbol never shifts that center.
class JmaRegionValueBadgeTextLayout {
  JmaRegionValueBadgeTextLayout(Polygon polygon) {
    final value = polygon.label!;
    _ownsMain = value.length > 1;
    main = _ownsMain
        ? (TextPainter(
            text: TextSpan(
              text: value.substring(0, 1),
              style: polygon.labelStyle,
            ),
            textDirection: TextDirection.ltr,
          )..layout())
        : polygon.textPainter!;
    final mainInk = jmaRegionValueInkBounds(main, value.substring(0, 1));
    var bounds = mainInk;
    final opticalCenter = jmaRegionValueOpticalCenter(main, value, mainInk);
    if (value.length > 1) {
      suffix = TextPainter(
        text: TextSpan(
          text: value.substring(1),
          style: polygon.labelStyle.copyWith(
            fontSize: polygon.labelStyle.fontSize! * .55,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      final suffixInk = jmaRegionValueInkBounds(suffix!, value.substring(1));
      suffixOffset = Offset(
        mainInk.right + 1.0 - suffixInk.left,
        mainInk.top + mainInk.height * .28 - suffixInk.center.dy,
      );
      bounds = mainInk.expandToInclude(suffixInk.shift(suffixOffset));
    }
    ink = bounds;
    center = opticalCenter;
  }
  late final bool _ownsMain;
  late final TextPainter main;
  TextPainter? suffix;
  Offset suffixOffset = Offset.zero;
  late final Rect ink;
  late final Offset center;
  void paint(Canvas canvas) {
    main.paint(canvas, Offset.zero);
    suffix?.paint(canvas, suffixOffset);
  }

  void dispose() {
    if (_ownsMain) main.dispose();
    suffix?.dispose();
  }
}

/// Rounded squares for region values, separate from circular station symbols.
/// Consumes the fill's existing Polygon label/position/text caches; does not
/// calculate intensities, merge source data or change camera/marker policies.
class JmaRegionValueBadgeLayer extends StatefulWidget {
  const JmaRegionValueBadgeLayer({
    super.key,
    required this.polygons,
    this.pairedGeometry,
    this.cpuFill,
    this.fillOpacity = 1.0,
    this.showBorder = false,
  });
  final Map<String, Object?> Function(List<Polygon>)? pairedGeometry;
  final Widget? cpuFill;
  final double fillOpacity;
  final bool showBorder;
  final List<Polygon> polygons;

  @override
  State<JmaRegionValueBadgeLayer> createState() =>
      _JmaRegionValueBadgeLayerState();
}

class _JmaRegionValueBadgeLayerState extends State<JmaRegionValueBadgeLayer> {
  static int _pairSerial = 0;
  late final String _pairId = 'jma_regions_${_pairSerial++}';
  VectorBasemapGpuOverlayController? _pairController;
  Object? _pairKey;
  bool? _submittedBorder;
  ({
    List<Polygon> polygons,
    Map<String, Object?> Function(List<Polygon>) geometry,
    double dpr,
    Size viewport,
    double opacity,
    bool border,
  })?
  _committedPair;
  int _generation = 0;
  List<Polygon> _labels = const [];
  final _projected = HashMap<Polygon, _ProjectedRegionValue>.identity();
  final _styles = <int, _BadgePaints>{};
  final _layouts = HashMap<Polygon, JmaRegionValueBadgeTextLayout>.identity();
  double? _zoom;
  Crs? _crs;

  @override
  void initState() {
    super.initState();
    _readLabels();
  }

  @override
  void didUpdateWidget(covariant JmaRegionValueBadgeLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.polygons, widget.polygons)) _readLabels();
  }

  void _readLabels() {
    for (final text in _layouts.values) {
      text.dispose();
    }
    _layouts.clear();
    _labels = widget.polygons
        .where((p) => p.label != null)
        .toList(growable: false);
    _projected.clear();
    _styles.clear();
  }

  @override
  void dispose() {
    _retirePair();
    for (final text in _layouts.values) {
      text.dispose();
    }
    super.dispose();
  }

  static const double _gpuSpriteEdge = 56.0;

  static ml.Expression<num> _buildGpuSizeExpression(Size viewport) {
    // MapLibre zoom = flutter_map zoom - 1; worldWidth = 256 * 2^(mlZoom + 1).
    const stops = <double>[2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14];
    final expr = <Object?>[
      'interpolate',
      ['linear'],
      ['zoom'],
    ];
    for (final mlZoom in stops) {
      final worldWidth = 256.0 * math.pow(2.0, mlZoom + 1.0);
      final edge = jmaRegionValueBadgeEdge(worldWidth, viewport);
      expr.add(mlZoom);
      expr.add((edge / _gpuSpriteEdge).clamp(0.1, 4.0));
    }
    return ml.Expression<num>.raw(expr);
  }

  List<GpuBadgeMarker> _buildGpuMarkers() {
    final markers = <GpuBadgeMarker>[];
    for (var i = 0; i < _labels.length; i++) {
      final polygon = _labels[i];
      final label = polygon.label;
      if (label == null || label.isEmpty) continue;
      final coord = polygon.labelPosition;
      if (!coord.latitude.isFinite || !coord.longitude.isFinite) continue;
      final color = (polygon.color ?? const Color(0xFF888888)).withValues(
        alpha: 1,
      );
      final argb = color.toARGB32();
      final style = _styles.putIfAbsent(argb, () => _BadgePaints(color));
      final layout = _layouts.putIfAbsent(
        polygon,
        () => JmaRegionValueBadgeTextLayout(polygon),
      );
      final spriteKey = 'jma_rbadge_${argb.toRadixString(16)}_$label';
      markers.add(
        GpuBadgeMarker(
          coordinate: coord,
          spriteKey: spriteKey,
          logicalSize: const Size.square(_gpuSpriteEdge),
          sortKey: i.toDouble(),
          paintSprite: (canvas, size) {
            final scaleToDesign =
                size.width / JmaRegionValueBadgePainter._designEdge;
            final ink = layout.ink;
            final center = layout.center;
            final textScale = math.min(
              1.0,
              math.min(
                (JmaRegionValueBadgePainter._designEdge - 4) / ink.width,
                (JmaRegionValueBadgePainter._designEdge - 6) / ink.height,
              ),
            );
            canvas.save();
            canvas.scale(scaleToDesign, scaleToDesign);
            canvas.drawRRect(JmaRegionValueBadgePainter._square, style.fill);
            canvas.drawRRect(JmaRegionValueBadgePainter._square, style.border);
            canvas.translate(
              JmaRegionValueBadgePainter._designEdge / 2 -
                  center.dx * textScale,
              JmaRegionValueBadgePainter._designEdge / 2 -
                  center.dy * textScale,
            );
            if (textScale != 1) canvas.scale(textScale);
            layout.paint(canvas);
            canvas.restore();
          },
        ),
      );
    }
    return markers;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.pairedGeometry != null) return _buildPair(context);
    _retirePair();
    if (_labels.isEmpty) return const SizedBox.shrink();
    final native = VectorBasemapGpuOverlayScope.useNativeLayersOf(context);
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    if (native && gpuScope != null && !gpuScope.controller.isDisposed) {
      final viewport = MediaQuery.sizeOf(context);
      return GpuBadgeMarkerLayer(
        markers: _buildGpuMarkers(),
        slot: VectorBasemapGpuLayerSlot.intensityFillBadges,
        iconSizeExpression: _buildGpuSizeExpression(viewport),
        allowOverlap: false,
        iconPadding: 3.0,
        fallbackBuilder: (_) => const SizedBox.shrink(),
      );
    }
    return native ? const SizedBox.shrink() : _buildCpuFallback(context);
  }

  void _retirePair() {
    final old = _pairController;
    if (old == null) return;
    _generation++;
    _pairController = null;
    _pairKey = null;
    _submittedBorder = null;
    _committedPair = null;
    if (!old.isDisposed) unawaited(old.removeGroup(_pairId));
  }

  Widget _buildPair(BuildContext context) {
    final scope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller =
        VectorBasemapGpuOverlayScope.useNativeLayersOf(context) &&
            scope != null &&
            scope.allowIntensityFills &&
            !scope.controller.isDisposed
        ? scope.controller
        : null;
    if (!identical(controller, _pairController)) {
      _retirePair();
      _pairController = controller;
    }
    if (controller != null) {
      final viewport = MediaQuery.sizeOf(context);
      final dpr = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0);
      final next = (
        polygons: widget.polygons,
        geometry: widget.pairedGeometry!,
        dpr: dpr,
        viewport: viewport,
        opacity: widget.fillOpacity,
        border: widget.showBorder,
      );
      if (_pairKey != next) {
        _pairKey = next;
        final gen = ++_generation;
        final existing = _committedPair;
        if (existing != null &&
            existing.geometry == next.geometry &&
            existing.dpr == next.dpr &&
            existing.border == next.border &&
            _samePairedPolygons(existing.polygons, next.polygons)) {
          unawaited(
            _updatePairProperties(
              controller,
              gen,
              viewport: existing.viewport == viewport ? null : viewport,
              opacity: existing.opacity == next.opacity ? null : next.opacity,
              onApplied: () => _committedPair = next,
            ).then((ok) {
              if (!ok &&
                  mounted &&
                  _generation == gen &&
                  !controller.isDisposed) {
                _pairKey = null;
              }
            }),
          );
        } else {
          _committedPair = null;
          unawaited(
            _publishPair(controller, gen, viewport, dpr).then((ok) {
              if (!mounted || _generation != gen || controller.isDisposed)
                return;
              if (ok) _committedPair = next;
            }),
          );
        }
      }
      // Style completion means commands were accepted, not that the frame
      // containing the symbols was presented. Do not first show a Flutter
      // version and then withdraw it at the unobservable native handoff.
      // Native owns the first reveal, including when atlas preparation waits.
      return const SizedBox.shrink();
    }
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }
    return Stack(
      children: [
        widget.cpuFill!,
        if (_labels.isNotEmpty) _buildCpuFallback(context),
      ],
    );
  }

  // The production paired geometry serializes polygon coordinates and RGB;
  // opacity is a paint property. The widget can rebuild these Polygon objects
  // on an alpha-only change while retaining their immutable topology lists.
  static bool _samePairedPolygons(List<Polygon> a, List<Polygon> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final l = a[i], r = b[i];
      if (identical(l, r)) continue;
      final c = l.color, d = r.color;
      if (!identical(l.points, r.points) ||
          (c == null) != (d == null) ||
          (c != null &&
              d != null &&
              (c.r != d.r || c.g != d.g || c.b != d.b)) ||
          l.label != r.label ||
          l.labelStyle != r.labelStyle ||
          ((l.label?.isNotEmpty ?? false) &&
              l.labelPosition != r.labelPosition)) {
        return false;
      }
    }
    return true;
  }

  Future<bool> _updatePairProperties(
    VectorBasemapGpuOverlayController controller,
    int gen, {
    required Size? viewport,
    required double? opacity,
    required VoidCallback onApplied,
  }) {
    if (viewport == null && opacity == null) {
      onApplied();
      return Future.value(true);
    }
    final iconSize = viewport == null
        ? null
        : _buildGpuSizeExpression(viewport);
    return controller.updateExistingLayersOnly(_pairId, (layers) {
      if (!mounted || gen != _generation || controller.isDisposed) return;
      for (final layer in layers) {
        if (layer is ml.FillStyleLayer && opacity != null) {
          layer.opacity = ml.Literal(opacity);
        } else if (layer is ml.SymbolStyleLayer && iconSize != null) {
          layer.iconSize = iconSize;
        }
      }
      onApplied();
    });
  }

  Future<bool> _publishPair(
    VectorBasemapGpuOverlayController controller,
    int gen,
    Size viewport,
    double dpr,
  ) async {
    bool live() => mounted && gen == _generation && !controller.isDisposed;
    bool ok = false;
    try {
      final geo = widget.pairedGeometry!(widget.polygons);
      final features = geo['features']! as List<Map<String, Object?>>;
      final images =
          <
            String,
            FutureOr<({ui.Image image, double pixelRatio, bool sdf})> Function()
          >{};
      for (final marker in _buildGpuMarkers()) {
        final id = '${marker.spriteKey}@${dpr.toStringAsFixed(1)}';
        if (!controller.hasRegisteredImage(id)) {
          images.putIfAbsent(
            id,
            () => () {
              if (!live()) throw StateError('Superseded JMA atlas generation');
              final recorder = ui.PictureRecorder();
              marker.paintSprite(
                Canvas(recorder)..scale(dpr, dpr),
                marker.logicalSize,
              );
              final picture = recorder.endRecording();
              try {
                return (
                  image: picture.toImageSync(
                    (marker.logicalSize.width * dpr).ceil(),
                    (marker.logicalSize.height * dpr).ceil(),
                  ),
                  pixelRatio: dpr,
                  sdf: false,
                );
              } finally {
                picture.dispose();
              }
            },
          );
        }
        features.add({
          'type': 'Feature',
          'geometry': {
            'type': 'Point',
            'coordinates': [
              marker.coordinate.longitude,
              marker.coordinate.latitude,
            ],
          },
          'properties': {'img': id, 'sk': marker.sortKey},
        });
      }
      if (!live()) return false;
      final ready = await controller.ensureImages(images);
      if (!live()) return false;
      if (!ready) throw StateError('JMA badge atlas unavailable');
      final border = widget.showBorder, opacity = widget.fillOpacity;
      final rebuild = _submittedBorder != null && _submittedBorder != border;
      _submittedBorder = border;
      ok = await controller.upsertGeoJsonGroup(
        groupId: _pairId,
        slot: VectorBasemapGpuLayerSlot.intensityFill,
        layerSlot: (l) => l is ml.SymbolStyleLayer
            ? VectorBasemapGpuLayerSlot.intensityFillBadges
            : VectorBasemapGpuLayerSlot.intensityFill,
        data: ml.GeoJsonData.json(geo),
        rebuildLayers: rebuild,
        updateExistingLayers: (layers) {
          if (!live()) return;
          for (final layer in layers) {
            if (layer is ml.FillStyleLayer) {
              layer.opacity = ml.Literal(opacity);
            } else if (layer is ml.SymbolStyleLayer) {
              layer.iconSize = _buildGpuSizeExpression(viewport);
            }
          }
        },
        buildLayers: (sourceId) => [
          ml.FillStyleLayer(
            id: '${_pairId}_fill',
            sourceId: sourceId,
            filter: const ml.Expression<bool>.raw(['has', 'c']),
            color: const ml.Expression<Color>.raw(['get', 'c']),
            opacity: ml.Literal(opacity),
            antialias: const ml.Literal(true),
          ),
          if (border)
            ml.LineStyleLayer(
              id: '${_pairId}_border',
              sourceId: sourceId,
              filter: const ml.Expression<bool>.raw(['has', 'c']),
              color: const ml.Expression<Color>.raw(['get', 'c']),
              width: const ml.Literal(1.0),
              cap: const ml.Literal(ml.LineCap.round),
              join: const ml.Literal(ml.LineJoin.round),
            ),
          ml.SymbolStyleLayer(
            id: '${_pairId}_badge',
            sourceId: sourceId,
            filter: const ml.Expression<bool>.raw(['has', 'img']),
            iconImage: const ml.Expression<String>.raw(['get', 'img']),
            iconSize: _buildGpuSizeExpression(viewport),
            iconOpacity: const ml.Literal(1.0),
            iconOpacityTransition: const ml.StyleTransition(
              duration: Duration.zero,
            ),
            sortKey: const ml.Expression<num>.raw(['get', 'sk']),
            zOrder: const ml.Literal(ml.SymbolZOrder.source),
            iconAllowOverlap: const ml.Literal(false),
            iconIgnorePlacement: const ml.Literal(false),
            iconPadding: const ml.Literal([3.0]),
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
    } catch (error) {
      if (live()) debugPrint('JMA paired regions: $error');
    }
    if (!live()) return false;
    if (!ok) {
      await controller.removeGroup(_pairId);
      // Reattempt on the next eligible build, without a setState retry loop
      // or a Flutter layer in the globally selected native renderer.
      if (live()) {
        _pairKey = null;
        _submittedBorder = null;
      }
    }
    return ok;
  }

  Widget _buildCpuFallback(BuildContext context) {
    final camera = MapCamera.of(context);
    if (camera.zoom != _zoom || camera.crs != _crs) {
      _projected.clear();
      _zoom = camera.zoom;
      _crs = camera.crs;
    }
    final edge = jmaRegionValueBadgeEdge(
      camera.getWorldWidthAtZoom(),
      camera.size,
    );
    final screen = Offset.zero & camera.size;
    final worldWidth = camera.getWorldWidthAtZoom();
    final origin = camera.pixelOrigin;
    final visible = <({Polygon polygon, Offset point})>[];
    // Bounded, per-frame spatial buckets avoid pairwise label comparisons.
    // Occupancy is not retained between frames or report changes.
    final occupied = <(int, int), List<Rect>>{};
    for (final polygon in _labels) {
      final placement = _projected.putIfAbsent(polygon, () {
        final bounds = polygon.boundingBox;
        final a = camera.projectAtZoom(bounds.northWest);
        final b = camera.projectAtZoom(bounds.southEast);
        return _ProjectedRegionValue(Rect.fromPoints(a, b));
      });
      final shift = worldWidth > 0
          ? ((camera.pixelBounds.center.dx - placement.bounds.center.dx) /
                        worldWidth)
                    .round() *
                worldWidth
          : 0.0;
      if (!placement.bounds
          .shift(Offset(shift, 0))
          .overlaps(camera.pixelBounds)) {
        continue;
      }
      // Expensive interior placement stays lazy for offscreen regions.
      final worldPoint = placement.point ??= camera.projectAtZoom(
        polygon.labelPosition,
      );
      final point = worldPoint.translate(shift, 0) - origin;
      final rectangle = Rect.fromCenter(
        center: point,
        width: edge,
        height: edge,
      );
      if (!rectangle.overlaps(screen)) continue;
      final padded = rectangle.inflate(3);
      final x0 = (padded.left / 40).floor(), x1 = (padded.right / 40).floor();
      final y0 = (padded.top / 40).floor(), y1 = (padded.bottom / 40).floor();
      var overlaps = false;
      for (var x = x0; x <= x1 && !overlaps; x++) {
        for (var y = y0; y <= y1 && !overlaps; y++) {
          overlaps = occupied[(x, y)]?.any((r) => r.overlaps(padded)) ?? false;
        }
      }
      if (overlaps) continue;
      for (var x = x0; x <= x1; x++) {
        for (var y = y0; y <= y1; y++) {
          (occupied[(x, y)] ??= []).add(padded);
        }
      }
      visible.add((polygon: polygon, point: point));
      final color = (polygon.color ?? const Color(0xFF888888)).withValues(
        alpha: 1,
      );
      _styles.putIfAbsent(color.toARGB32(), () => _BadgePaints(color));
      _layouts.putIfAbsent(
        polygon,
        () => JmaRegionValueBadgeTextLayout(polygon),
      );
    }
    if (visible.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: MobileLayerTransformer(
        child: RepaintBoundary(
          child: CustomPaint(
            size: camera.size,
            isComplex: true,
            painter: JmaRegionValueBadgePainter._(
              labels: visible,
              styles: _styles,
              layouts: _layouts,
              edge: edge,
            ),
          ),
        ),
      ),
    );
  }
}

class JmaRegionValueBadgePainter extends CustomPainter {
  JmaRegionValueBadgePainter._({
    required this.labels,
    required Map<int, _BadgePaints> styles,
    required Map<Polygon, JmaRegionValueBadgeTextLayout> layouts,
    required this.edge,
  }) : _styles = styles,
       _layouts = layouts;
  final double edge;
  static const _designEdge = 28.0;
  static final _square = RRect.fromRectAndRadius(
    const Rect.fromLTWH(0, 0, _designEdge, _designEdge),
    const Radius.circular(4.2),
  );
  final List<({Polygon polygon, Offset point})> labels;
  final Map<int, _BadgePaints> _styles;
  final Map<Polygon, JmaRegionValueBadgeTextLayout> _layouts;

  @override
  void paint(Canvas canvas, Size size) {
    for (final label in labels) {
      final color = (label.polygon.color ?? const Color(0xFF888888)).withValues(
        alpha: 1,
      );
      final style = _styles[color.toARGB32()]!;
      final layout = _layouts[label.polygon]!;
      final ink = layout.ink;
      final center = layout.center;
      final scale = math.min(
        1.0,
        math.min((_designEdge - 4) / ink.width, (_designEdge - 6) / ink.height),
      );
      canvas.save();
      canvas.translate(label.point.dx - edge / 2, label.point.dy - edge / 2);
      canvas.scale(edge / _designEdge);
      canvas.drawRRect(_square, style.fill);
      canvas.drawRRect(_square, style.border);
      canvas.translate(
        _designEdge / 2 - center.dx * scale,
        _designEdge / 2 - center.dy * scale,
      );
      if (scale != 1) canvas.scale(scale);
      layout.paint(canvas);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant JmaRegionValueBadgePainter oldDelegate) =>
      !identical(oldDelegate.labels, labels);
}

class _BadgePaints {
  _BadgePaints(Color regionColor) {
    fill = Paint()..color = jmaRegionValueBadgeColor(regionColor);
    border = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = HSLColor.fromColor(regionColor)
          .withLightness(HSLColor.fromColor(regionColor).lightness * .7)
          .toColor()
          .withValues(alpha: .78);
  }
  late final Paint fill;
  late final Paint border;
}

class _ProjectedRegionValue {
  _ProjectedRegionValue(this.bounds);
  final Rect bounds;
  Offset? point;
}
