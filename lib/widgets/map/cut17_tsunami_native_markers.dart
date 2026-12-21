import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_map/flutter_map.dart';

import '../../models/tsunami_message.dart';

import 'package:maplibre/maplibre.dart' as ml;

import 'vector_basemap_gpu_overlays.dart';

/// Only the source widget is rasterized into the atlas when its appearance
/// changes. MapLibre alone projects, rotates, scales and composites the sprites.
class TsunamiNativeSprite {
  const TsunamiNativeSprite({
    required this.latitude,
    required this.longitude,
    required this.visualKey,
    required this.size,
    required this.body,
    this.offset = Offset.zero,
    this.attributes = const {},
  });
  final double latitude, longitude;
  final Object visualKey;
  final Size size;
  final Widget body;
  final Map<String, Object?> attributes;

  /// Logical offset of sprite centre relative to the geographic coordinate,
  /// before icon-size. FlutterMap MarkerLayer uses height * alignment.y / 2.
  final Offset offset;
}

VectorBasemapGpuLayerSlot tsunamiCoastSlot(TsunamiSource src) => switch (src) {
  TsunamiSource.jma => VectorBasemapGpuLayerSlot.tsunamiCoastJma,
  TsunamiSource.nmefc => VectorBasemapGpuLayerSlot.tsunamiCoastNmefc,
  TsunamiSource.ptwc => VectorBasemapGpuLayerSlot.tsunamiCoastPtwc,
  TsunamiSource.ntwc => VectorBasemapGpuLayerSlot.tsunamiCoastNtwc,
  TsunamiSource.incois => VectorBasemapGpuLayerSlot.tsunamiCoastIncois,
  TsunamiSource.cat => VectorBasemapGpuLayerSlot.tsunamiCoastCat,
  TsunamiSource.cwa => VectorBasemapGpuLayerSlot.tsunamiCoastCwa,
};
VectorBasemapGpuLayerSlot tsunamiGaugeSlot(TsunamiSource src) => switch (src) {
  TsunamiSource.jma => VectorBasemapGpuLayerSlot.tsunamiJmaGauges,
  TsunamiSource.nmefc => VectorBasemapGpuLayerSlot.tsunamiGaugeNmefc,
  TsunamiSource.ptwc => VectorBasemapGpuLayerSlot.tsunamiGaugePtwc,
  TsunamiSource.ntwc => VectorBasemapGpuLayerSlot.tsunamiGaugeNtwc,
  TsunamiSource.incois => VectorBasemapGpuLayerSlot.tsunamiGaugeIncois,
  TsunamiSource.cat => VectorBasemapGpuLayerSlot.tsunamiGaugeCat,
  TsunamiSource.cwa => VectorBasemapGpuLayerSlot.tsunamiGaugeCwa,
};
VectorBasemapGpuLayerSlot tsunamiInternationalSlot(TsunamiSource src) =>
    switch (src) {
      TsunamiSource.ptwc => VectorBasemapGpuLayerSlot.tsunamiOriginPtwc,
      TsunamiSource.ntwc => VectorBasemapGpuLayerSlot.tsunamiOriginNtwc,
      TsunamiSource.incois => VectorBasemapGpuLayerSlot.tsunamiOriginIncois,
      TsunamiSource.cat => VectorBasemapGpuLayerSlot.tsunamiOriginCat,
      TsunamiSource.cwa => VectorBasemapGpuLayerSlot.tsunamiOriginCwa,
      _ => throw ArgumentError.value(
        src,
        'source',
        'not an international bulletin',
      ),
    };

/// Keeps the original Tooltip overlay, hit rectangle, hover and long press.
/// An explicit touch tap additionally shows the same tooltip. A drag is
/// resolved by the map's pan recognizer instead; desktop click is unchanged.
class _TooltipTarget extends StatefulWidget {
  const _TooltipTarget({required this.message, required this.tapOnTouch});
  final String message;
  final bool tapOnTouch;
  @override
  State<_TooltipTarget> createState() => _TooltipTargetState();
}

class _TooltipTargetState extends State<_TooltipTarget> {
  final key = GlobalKey<TooltipState>();
  @override
  Widget build(BuildContext context) => Tooltip(
    key: key,
    message: widget.message,
    child: widget.tapOnTouch
        ? GestureDetector(
            supportedDevices: const {
              PointerDeviceKind.touch,
              PointerDeviceKind.stylus,
            },
            behavior: HitTestBehavior.opaque,
            onTap: () => key.currentState?.ensureTooltipVisible(),
            child: const SizedBox.expand(),
          )
        : const SizedBox.expand(),
  );
}

/// Both branches share the same literal Tooltip text and original visual child;
/// no reimplementation of region names, wave-height formatting or symbol paint.
Widget tsunamiNativeTooltips({
  required List<Marker> original,
  required List<Object> visualKeys,
  required String Function(Marker marker) role,
  required Object revision,
  required VectorBasemapGpuLayerSlot slot,
  bool tapOnTouch = false,
}) {
  assert(original.length == visualKeys.length);
  return TsunamiNativeMarkerLayer(
    revision: revision,
    slot: slot,
    sprites: [
      for (var i = 0; i < original.length; i++)
        TsunamiNativeSprite(
          latitude: original[i].point.latitude,
          longitude: original[i].point.longitude,
          visualKey: visualKeys[i],
          attributes: {'rqRole': role(original[i])},
          size: Size(original[i].width, original[i].height),
          body: (original[i].child as Tooltip).child!,
        ),
    ],
    controls: MarkerLayer(
      markers: [
        for (final marker in original)
          Marker(
            point: marker.point,
            width: marker.width,
            height: marker.height,
            alignment: marker.alignment,
            rotate: marker.rotate,
            child: _TooltipTarget(
              message: (marker.child as Tooltip).message!,
              tapOnTouch: tapOnTouch,
            ),
          ),
      ],
    ),
  );
}

/// Snapshot context-dependent style before starting async atlas preparation.
class _SpriteContext {
  _SpriteContext(BuildContext c)
    : view = View.of(c),
      media = MediaQuery.of(c),
      direction = Directionality.of(c),
      style = DefaultTextStyle.of(c),
      theme = Theme.of(c),
      iconTheme = IconTheme.of(c),
      locale = Localizations.maybeLocaleOf(c);
  final ui.FlutterView view;
  final MediaQueryData media;
  final TextDirection direction;
  final DefaultTextStyle style;
  final ThemeData theme;
  final IconThemeData iconTheme;
  final Locale? locale;
  Object get visualKey => (
    media.textScaler,
    media.boldText,
    media.devicePixelRatio,
    direction,
    style.style,
    style.textAlign,
    theme,
    iconTheme,
    locale,
  );
  Widget wrap(Widget body) => MediaQuery(
    data: media,
    child: Directionality(
      textDirection: direction,
      child: Theme(
        data: theme,
        child: DefaultTextStyle(
          style: style.style,
          textAlign: style.textAlign,
          softWrap: style.softWrap,
          overflow: style.overflow,
          maxLines: style.maxLines,
          textWidthBasis: style.textWidthBasis,
          textHeightBehavior: style.textHeightBehavior,
          child: IconTheme(data: iconTheme, child: body),
        ),
      ),
    ),
  );
}

/// This RenderView is never added to RendererBinding and never calls
/// compositeFrame. The only visible copy is the uploaded style texture.
ui.Image _paintSprite(
  _SpriteContext ctx,
  TsunamiNativeSprite sprite,
  double ratio,
) {
  final boundary = RenderRepaintBoundary();
  final constraints = BoxConstraints.tight(sprite.size);
  final view = RenderView(
    view: ctx.view,
    configuration: ViewConfiguration(
      logicalConstraints: constraints,
      physicalConstraints: constraints,
      devicePixelRatio: 1,
    ),
    child: boundary,
  );
  final pipeline = PipelineOwner()..rootNode = view;
  final focus = FocusManager();
  final owner = BuildOwner(focusManager: focus);
  view.prepareInitialFrame();
  final root = RenderObjectToWidgetAdapter<RenderBox>(
    container: boundary,
    child: ctx.wrap(sprite.body),
  ).attachToRenderTree(owner);
  try {
    owner.buildScope(root);
    pipeline.flushLayout();
    pipeline.flushCompositingBits();
    pipeline.flushPaint();
    return boundary.toImageSync(pixelRatio: ratio);
  } finally {
    RenderObjectToWidgetAdapter<RenderBox>(container: boundary)
        .attachToRenderTree(owner, root);
    owner.buildScope(root);
    owner.finalizeTree();
    pipeline.rootNode = null;
    view.child = null;
    boundary.dispose();
    view.dispose();
    pipeline.dispose();
    focus.dispose();
  }
}

const tsunamiGaugeMinScale = .30, tsunamiGaugeMaxScale = 1.60;

/// Flutter zoom is native zoom + 1. Same clamped exponential as scaleAtZoom.
/// The root interpolate uses the exact two clamp intersections, not sample knots.
ml.Expression<num> tsunamiGaugeNativeScale() {
  double x(double scale) =>
      4 + 2 * math.log((scale * 14 / .78 - 4) / 10) / math.ln2;
  return ml.Expression<num>.raw([
    'interpolate',
    ['exponential', math.sqrt(2)],
    ['zoom'],
    x(tsunamiGaugeMinScale),
    tsunamiGaugeMinScale,
    x(tsunamiGaugeMaxScale),
    tsunamiGaugeMaxScale,
  ]);
}

class TsunamiNativeMarkerLayer extends StatefulWidget {
  const TsunamiNativeMarkerLayer({
    super.key,
    required this.sprites,
    required this.slot,
    required this.revision,
    required this.controls,
    this.scaleGauge = false,
    this.groupPrefix = 'tsunamiNativeMarkers',
    this.keepRecentSprites = 0,
  });
  final List<TsunamiNativeSprite> sprites;
  final VectorBasemapGpuLayerSlot slot;

  /// Exact equality, not a hash. Pan/pinch must never reupload unchanged data.
  final Object revision;
  final bool scaleGauge;
  final String groupPrefix;
  final int keepRecentSprites;
  final Widget controls;
  @override
  State<TsunamiNativeMarkerLayer> createState() =>
      _TsunamiNativeMarkerLayerState();
}

class _TsunamiNativeMarkerLayerState extends State<TsunamiNativeMarkerLayer> {
  static int sequence = 0;
  late final group = '${widget.groupPrefix}_${++sequence}';
  int imageSeq = 0, epoch = 0;
  Future<void> jobs = Future.value();
  Object? current;
  Object? ready;
  VectorBasemapGpuOverlayController? ctrl;
  final pool = <Object, String>{};

  void enqueue(Future<void> Function() f) {
    jobs = jobs.then((_) => f()).catchError((Object e, StackTrace s) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: e,
          stack: s,
          library: 'RhythmQuake tsunami GPU',
        ),
      );
    });
  }

  void clear(VectorBasemapGpuOverlayController? c, Iterable<String> ids) {
    if (c == null) return;
    final old = ids.toList();
    enqueue(() async {
      if (c.isDisposed) return;
      await c.removeGroup(group);
      for (final id in old) {
        if (!c.isDisposed) await c.style.removeImage(id);
      }
    });
  }

  void refresh() {
    final c = VectorBasemapGpuOverlayScope.maybeOf(context)?.controller;
    if (!identical(c, ctrl)) {
      ++epoch;
      clear(ctrl, pool.values);
      pool.clear();
      current = null;
      ready = null;
      ctrl = c;
    }
    if (c == null || c.isDisposed) return;
    final ctx = _SpriteContext(context);
    final revision = (
      widget.revision,
      ctx.visualKey,
      widget.slot,
      widget.scaleGauge,
    );
    if (revision == current) return;
    current = revision;
    final serial = ++epoch;
    final rows = widget.sprites, slot = widget.slot, scaled = widget.scaleGauge;
    final ratio =
        ctx.media.devicePixelRatio * (scaled ? tsunamiGaugeMaxScale : 1);
    enqueue(() async {
      if (serial != epoch || c.isDisposed) return;
      final used = <Object>{};
      final features = <Map<String, Object?>>[];
      for (final sprite in rows) {
        final key = (sprite.visualKey, sprite.size, ctx.visualKey);
        used.add(key);
        var id = pool.remove(key);
        if (id == null) {
          id = 'rq_${group}_${++imageSeq}';
          final image = _paintSprite(ctx, sprite, ratio);
          try {
            await c.style.addImageFromUiImage(
              id: id,
              image: image,
              pixelRatio: ratio,
              options: const ml.StyleImageOptions(sdf: false),
            );
          } finally {
            image.dispose();
          }
          if (serial != epoch || c.isDisposed) {
            if (!c.isDisposed) await c.style.removeImage(id);
            return;
          }
        }
        pool[key] = id;
        features.add({
          'type': 'Feature',
          'geometry': {
            'type': 'Point',
            'coordinates': [sprite.longitude, sprite.latitude],
          },
          'properties': {
            ...sprite.attributes,
            'rqSlot': slot.name,
            'img': id,
            'rank': features.length,
          },
        });
      }
      if (serial != epoch || c.isDisposed) return;
      if (features.isEmpty) {
        await c.removeGroup(group);
      } else {
        final offset = rows.first.offset;
        assert(rows.every((row) => row.offset == offset));
        final ok = await c.upsertGeoJsonGroup(
          groupId: group,
          slot: slot,
          traceLabel: slot.name,
          data: ml.GeoJsonData.json({
            'type': 'FeatureCollection',
            'features': features,
          }),
          buildLayers: (src) => [
            ml.SymbolStyleLayer(
              id: 'rq_lyr_$group',
              sourceId: src,
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconSize: scaled
                  ? tsunamiGaugeNativeScale()
                  : const ml.Literal(1),
              iconOffset: ml.Literal(offset),
              iconAnchor: const ml.Literal(ml.IconAnchor.center),
              // MarkerLayer default rotate:false rotates its children with the map.
              iconRotationAlignment: const ml.Literal(
                ml.IconRotationAlignment.map,
              ),
              iconPitchAlignment: const ml.Literal(
                ml.IconPitchAlignment.viewport,
              ),
              iconAllowOverlap: const ml.Literal(true),
              iconIgnorePlacement: const ml.Literal(true),
              zOrder: const ml.Literal(ml.SymbolZOrder.source),
              sortKey: const ml.Expression<num>.raw(['get', 'rank']),
            ),
          ],
        );
        if (!ok) {
          if (serial == epoch) current = null;
          throw StateError('MapLibre rejected $group');
        }
      }
      if (serial != epoch || c.isDisposed) return;
      if (mounted) setState(() => ready = revision);
      final inactive = pool.keys.where((k) => !used.contains(k)).toList();
      final evict = math.max(0, inactive.length - widget.keepRecentSprites);
      for (final key in inactive.take(evict)) {
        final id = pool[key]!;
        await c.style.removeImage(id);
        pool.remove(key);
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    refresh();
  }

  @override
  void didUpdateWidget(covariant TsunamiNativeMarkerLayer old) {
    super.didUpdateWidget(old);
    if (old.slot != widget.slot) {
      // Generic upsert reuses the current group slot; a source product switch
      // is structural and must retire its own group before installing another.
      final c = ctrl;
      if (c != null && !c.isDisposed) enqueue(() => c.removeGroup(group));
    }
    refresh();
  }

  @override
  void dispose() {
    ++epoch;
    clear(ctrl, pool.values);
    pool.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => current != null && current == ready
      ? widget.controls
      : const SizedBox.shrink();
}
