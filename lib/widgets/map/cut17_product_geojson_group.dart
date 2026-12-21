import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../core/utils/world_wrap.dart';
import 'vector_basemap_gpu_overlays.dart';

typedef ProductSprite = ({ui.Image image, double pixelRatio, bool sdf});
typedef SpriteFactories = Map<String, FutureOr<ProductSprite> Function()>;

/// A style-owned native group. Camera changes by themselves never resubmit a
/// product; its caller supplies an explicit, render-equivalent revision.
class ProductGeoJsonGroup extends StatefulWidget {
  const ProductGeoJsonGroup({
    super.key,
    required this.group,
    required this.slot,
    required this.revision,
    required this.features,
    required this.layers,
    this.sprites,
    this.whenCommitted,
    this.propertiesRevision,
    this.updateProperties,
  });
  final String group;
  final VectorBasemapGpuLayerSlot slot;
  final Object revision;
  final List<Map<String, Object?>> Function() features;
  final List<ml.StyleLayer> Function(String source, String id) layers;
  final SpriteFactories Function()? sprites;
  final Widget? whenCommitted;
  final Object? propertiesRevision;
  final void Function(List<ml.StyleLayer>)? updateProperties;
  @override
  State<ProductGeoJsonGroup> createState() => _GroupState();
}

class _GroupState extends State<ProductGeoJsonGroup> {
  static int _seq = 0;
  late final _id = '${widget.group}_${++_seq}';
  VectorBasemapGpuOverlayController? _owner;
  Object? _revision;
  bool _ready = false;
  Object? _appliedProperties;
  int _generation = 0;
  void _detach() {
    ++_generation;
    final owner = _owner;
    if (owner != null && !owner.isDisposed) unawaited(owner.removeGroup(_id));
    _owner = null;
    _revision = null;
    _ready = false;
    _appliedProperties = null;
  }

  @override
  void dispose() {
    _detach();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(ProductGeoJsonGroup old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    final controller = VectorBasemapGpuOverlayScope.maybeOf(context)
        ?.controller;
    if (!identical(controller, _owner)) {
      _detach();
      _owner = controller;
    }
    if (controller == null || controller.isDisposed) return;
    if (widget.revision == _revision) {
      if (_ready && _appliedProperties != widget.propertiesRevision) {
        _applyProperties(controller);
      }
      return;
    }
    _revision = widget.revision;
    _ready = false;
    final generation = ++_generation;
    unawaited(_submit(controller, generation, widget));
  }

  Future<void> _submit(
    VectorBasemapGpuOverlayController c,
    int generation,
    ProductGeoJsonGroup config,
  ) async {
    bool current() => mounted && _generation == generation && !c.isDisposed;
    final factories = config.sprites?.call();
    if (factories != null && factories.isNotEmpty) {
      if (!await c.ensureImages(factories) || !current()) return;
    }
    if (!current()) return;
    final ok = await c.upsertGeoJsonGroup(
      groupId: _id,
      slot: config.slot,
      data: ml.GeoJsonData.json({
        'type': 'FeatureCollection',
        'features': config.features(),
      }),
      traceLabel: config.group,
      buildLayers: (s) => config.layers(s, _id),
    );
    if (!current()) return;
    if (!ok) {
      debugPrint('Native map group ${config.group} submission rejected.');
      return;
    }
    _ready = true;
    _appliedProperties = config.propertiesRevision;
    if (_appliedProperties != widget.propertiesRevision) _applyProperties(c);
    if (widget.whenCommitted != null) setState(() {});
  }

  void _applyProperties(VectorBasemapGpuOverlayController c) {
    final fn = widget.updateProperties;
    if (fn == null) return;
    _appliedProperties = widget.propertiesRevision;
    unawaited(c.updateExistingLayersOnly(_id, fn));
  }

  @override
  Widget build(BuildContext context) => _ready
      ? widget.whenCommitted ?? const SizedBox.shrink()
      : const SizedBox.shrink();
}

List<List<double>> productLine(
  List<LatLng> points, {
  double? around,
  bool close = false,
}) {
  if (points.isEmpty) return [];
  var reference = around ?? points.first.longitude;
  final coords = <List<double>>[];
  for (final point in points) {
    reference = WorldWrap.longitudeClosestTo(point.longitude, reference);
    coords.add([reference, point.latitude]);
  }
  if (close &&
      (coords.last[0] != coords.first[0] ||
          coords.last[1] != coords.first[1])) {
    coords.add(coords.first);
  }
  return coords;
}

List<List<List<double>>> productRings(List<List<LatLng>> rings) {
  if (rings.isEmpty || rings.first.isEmpty) return [];
  return [
    for (final ring in rings)
      productLine(ring, around: rings.first.first.longitude, close: true),
  ];
}

Map<String, Object?> productFeature(
  String kind,
  Object coords,
  Map<String, Object?> props,
) => {
  'type': 'Feature',
  'geometry': {'type': kind, 'coordinates': coords},
  'properties': props,
};
List<ml.StyleLayer> productPolygonLayers(String source, String id) => [
  ml.FillStyleLayer(
    id: '${id}_fill',
    sourceId: source,
    color: const ml.Expression<Color>.raw(['get', 'fc']),
    opacity: const ml.Expression<num>.raw(['get', 'fo']),
  ),
  ml.LineStyleLayer(
    id: '${id}_border',
    sourceId: source,
    color: const ml.Expression<Color>.raw(['get', 'bc']),
    opacity: const ml.Expression<num>.raw(['get', 'bo']),
    width: const ml.Expression<num>.raw(['get', 'bw']),
  ),
];
