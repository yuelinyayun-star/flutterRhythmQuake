import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:maplibre_native/src/extensions.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as mln;
import 'package:maplibre_platform_interface/maplibre_platform_interface.dart';

/// Implementation of the [StyleController] on the MapLibre Native C API.
///
/// Sources and layers reach the map as style JSON, the form the C API takes
/// them in.
class StyleControllerNative extends StyleController
    with StyleStateMixin
    implements StyleBackend {
  /// Creates a style controller for a map.
  StyleControllerNative(this._map, {this.onTransitionOptionsSet});

  final mln.MapHandle _map;

  /// The native renderer's actual resource-completion and render generation.
  /// Only read while handing a weather raster frame to its successor.
  ({bool loaded, int generation}) get weatherRasterReadiness {
    final snap = _map.getSnapshot();
    return (loaded: snap.fullyLoaded, generation: snap.latestRenderUpdateGeneration);
  }


  /// Synchronous native projection of the CURRENT rendered map viewport. No
  /// camera event or asynchronous lookup between this check and style.batch.
  /// Longitudes stay unwrapped; test against every copy of the raster.
  bool weatherRasterOutsideViewport(List<double> b) {
    final view = _map.getSnapshot().view;
    final w = view.extent.width.toDouble(), h = view.extent.height.toDouble();
    if (w <= 0 || h <= 0 || view.camera.pitch != 0) return false;
    final p = mln.MapProjectionHandle.create(view);
    try {
      final corners = p.latLngsForPixelsUnwrapped([
        const mln.ScreenPoint(), mln.ScreenPoint(x:w),
        mln.ScreenPoint(x:w,y:h), mln.ScreenPoint(y:h),
      ]);
      if (corners.length != 4 ||
          corners.any((c) => !c.latitude.isFinite || !c.longitude.isFinite)) return false;
      final lats = corners.map((c)=>c.latitude).toList()..sort();
      final lons = corners.map((c)=>c.longitude).toList()..sort();
      return lats.last < b[1] || lats.first > b[3] ||
          ((lons.first - b[2])/360).ceil() > ((lons.last - b[0])/360).floor();
    } finally { p.release(); }
  }


  /// Runs before the style's transition options change, whichever way:
  /// [setPlacementTransitions], [setTransition], or a newer style, which
  /// brings its own.
  final void Function()? onTransitionOptionsSet;

  /// Keeps the style's transition duration and delay, as the platform SDKs'
  /// switches did.
  @override
  Future<void> setPlacementTransitions({required bool enabled}) async {
    if (_replaced) return;
    onTransitionOptionsSet?.call();
    final options = await _map.getStyleTransitionOptions();
    // A style set meanwhile has its own options, with them on.
    if (_replaced) return;
    await _map.setStyleTransitionOptions(
      options.copyWith(enablePlacementTransitions: enabled),
    );
  }

  @override
  late final StyleSources sources = StyleSources(this, layers: () => layers);

  @override
  late final StyleLayers layers = StyleLayers(this, sources: sources);

  List<String> _cachedAttributions = const [];
  var _disposed = false;

  /// A newer style was set on the map, so the map's style commands no
  /// longer reach this one. A controller that was replaced while it loaded
  /// never becomes the style of the map.
  bool get replaced => _replaced;
  bool get _replaced => _disposed || _replacedByNewer;
  var _replacedByNewer = false;

  /// Called when a newer style is set on the map, before its load is queued.
  void markReplaced() {
    onTransitionOptionsSet?.call();
    _replacedByNewer = true;
    layers.markReplaced();
    sources.markReplaced();
    markStyleStateReplaced();
  }

  /// Fills [layers] and [sources] from the style that the map loaded, and
  /// reads its attributions.
  Future<void> load() async {
    final style = await _map.getLoadedStyleJson();
    if (_replaced) return;
    if (style case {'sources': final Map<String, Object?> styleSources}) {
      sources.load(styleSources);
    }
    if (style case {'layers': final List<Object?> styleLayers}) {
      layers.load(styleLayers.whereType<Map<String, Object?>>());
    }
    if (style case final Map<String, Object?> style) loadStyleState(style);
    await refreshAttributions();
  }

  @override
  void batch(void Function() updates) {
    final discarding = _map.discarding;
    discarding.beginCommandGroup();
    try {
      updates();
    } finally {
      discarding.endCommandGroup();
    }
  }

  // Register the typed source with the style collection, but source tile
  // requests stay entirely inside the native callback bridge (no tile URLs).
  final _pendingWindSources = <String, mln.CustomVectorSourceOptions>{};

  Future<void> addWindVectorSource(String id, mln.CustomVectorSourceOptions options) async {
    if (_replaced) throw StateError('Map style is no longer active');
    _pendingWindSources[id] = options;
    try {
      await sources.add(VectorSource.tiles(id: id, tiles: const []));
    } finally {
      _pendingWindSources.remove(id);
    }
  }

  void setWindVectorTile(String id, mln.CanonicalTileId tile, Uint8List bytes) {
    if (_replaced) return;
    _map.discarding.setCustomVectorSourceTileData(
      id, tile, mln.StyleVectorTileEncoding.mvt, bytes,
    );
  }

  @override
  Future<void> addSource(Source source) async { 
    final wind = _pendingWindSources.remove(source.id);
    if (wind != null) {
      await _map.addCustomVectorSource(source.id, wind);
      return;
    }
    if (source is ImageSourceBytes || source is ImageSourceProvider) {
      return _addImageSourceImage(source as ImageSource);
    }
    if (source is VideoSource) {
      throw UnsupportedError('Video sources are only supported on web.');
    }
    final json = source.toJson();
    if (json == null) {
      throw UnimplementedError(
        'The source is not supported: ${source.runtimeType}',
      );
    }
    await _map.addStyleSourceJson(source.id, json);
    // Sources with inline tiles know their attribution now; a TileJSON source
    // reports it with a source change once its TileJSON loads.
    await refreshAttributions();
  }

  /// Adds an image source with decoded pixels, since the style JSON of an
  /// image source only takes a URL. Decoding takes a while, so the source
  /// starts with an empty image: calls after this one must find it on the
  /// map.
  Future<void> _addImageSourceImage(ImageSource source) async {
    final quad = source.coordinates;
    final added = _map.addImageSourceImage(
      source.id,
      [
        quad.topLeft,
        quad.topRight,
        quad.bottomRight,
        quad.bottomLeft,
      ].map((p) => p.toMln()).toList(),
      _emptyImage,
    );
    // Whether the source is still on the map: it may have been removed or
    // replaced meanwhile, and a new style on the map takes the image of
    // this one nowhere. Moving its corners keeps the image.
    bool current() =>
        !_replaced &&
        switch ((source, sources[source.id])) {
          (
            ImageSourceBytes(:final bytes),
            ImageSourceBytes(bytes: final now),
          ) =>
            identical(bytes, now),
          (
            ImageSourceProvider(:final image),
            ImageSourceProvider(image: final now),
          ) =>
            identical(image, now),
          _ => false,
        };
    await added;
    final mln.PremultipliedRgba8Image pixels;
    try {
      final image = switch (source) {
        ImageSourceBytes(:final bytes) => await _decodeImage(bytes),
        ImageSourceProvider(:final image) => await resolveImageProvider(image),
        ImageSourceUrl() => throw ArgumentError.value(source, 'source'),
      };
      try {
        pixels = await _premultipliedImage(image, source.id);
      } finally {
        image.dispose();
      }
    } catch (_) {
      // The collection takes the source out again.
      if (current()) _map.discarding.removeStyleSource(source.id);
      rethrow;
    }
    if (current()) await _map.setImageSourceImage(source.id, pixels);
  }

  /// A transparent image of one pixel, the image of an image source until
  /// its image is decoded.
  static final _emptyImage = mln.PremultipliedRgba8Image(
    width: 1,
    height: 1,
    stride: 4,
    pixels: Uint8List(4),
  );

  @override
  Future<void> addLayer(
    Map<String, Object?> json, {
    String? belowLayerId,
  }) async {
    await _map.addStyleLayerJson(json, beforeLayerId: belowLayerId);
  }

  @override
  Future<void> removeLayer(String id) =>
      _checkUnlessMissing(_map.removeStyleLayer(id));

  @override
  void moveLayer(String id, {String? belowLayerId}) =>
      _map.discarding.moveStyleLayer(id, beforeLayerId: belowLayerId);

  // The command runs in order with later ones, so an animation doesn't wait
  // for each frame's update.
  @override
  void setLayerProperty(
    String layerId,
    String name,
    Object? value, {
    required bool layout,
  }) => _map.discarding.setStyleLayerProperty(layerId, name, value);

  @override
  void setFilter(String layerId, Object? filter) =>
      _map.discarding.setStyleLayerProperty(layerId, 'filter', filter);

  @override
  void setZoomRange(String layerId, double minZoom, double maxZoom) {
    final discarding = _map.discarding;
    discarding.setStyleLayerProperty(layerId, 'minzoom', minZoom);
    discarding.setStyleLayerProperty(layerId, 'maxzoom', maxZoom);
  }

  @override
  Future<void> removeSource(String id) async {
    await _checkUnlessMissing(_map.removeStyleSource(id));
    await refreshAttributions();
  }

  // Only text freshly provided by the trusted encoder is opted in. Ordinary
  // GeoJsonData.text/map keep their Dart validation and error semantics.
  final _encodedUpdates = Expando<bool>('encodedGeoJsonUpdate');

  Future<void> updateTrustedEncodedGeoJson(String id, String text) async {
    final data = GeoJsonDataText(text);
    _encodedUpdates[data] = true;
    try {
      // Preserve detached/ownership checks and the current source specification.
      await sources.updateGeoJsonData(id, data);
    } finally {
      _encodedUpdates[data] = null;
    }
  }

  final _trustedUtf8 = Expando<Uint8List>('workerEncodedGeoJson');
  Future<void> updateWorkerEncodedGeoJson(String id, String text, Uint8List bytes) async {
    final data = GeoJsonDataText(text);
    _trustedUtf8[data] = bytes;
    try {
      await sources.updateGeoJsonData(id, data);
    } finally {
      _trustedUtf8[data] = null;
    }
  }

  @override
  Future<void> setGeoJsonData(String id, GeoJsonData data) async {
    final bytes = _trustedUtf8[data];
    try {
      // The map prepares the data in the background.
      if (bytes != null) {
        await _map.setTrustedGeoJsonSourceBytes(id, bytes);
      } else if (data is GeoJsonDataText && _encodedUpdates[data] == true) {
        await _map.setTrustedGeoJsonSourceText(id, data.text);
      } else {
        await _map.setGeoJsonSourceData(id, data.toJson());
      }
    } on mln.MaplibreException catch (error) {
      // Newer data for the source replaced this data before it was ready.
      if (error.status != mln.Status.cancelled) rethrow;
    }
  }

  @override
  Future<void> setGeoJsonUrl(String id, String url) async {
    await _map.setGeoJsonSourceUrl(id, url);
  }

  @override
  Future<void> setImageCoordinates(String id, LngLatQuad coordinates) async {
    await _map.setImageSourceCoordinates(id, [
      for (final corner in [
        coordinates.topLeft,
        coordinates.topRight,
        coordinates.bottomRight,
        coordinates.bottomLeft,
      ])
        corner.toMln(),
    ]);
  }

  @override
  Future<void> setTiles(
    String id,
    List<String> tiles,
    Map<String, Object?> specification,
  ) => _replaceTileSource(id, specification);

  @override
  Future<void> setTileJsonUrl(
    String id,
    String url,
    Map<String, Object?> specification,
  ) => _replaceTileSource(id, specification);

  /// The C API can't change the tiles or URL of a source, so this removes the
  /// layers that use the source, swaps the source and adds the layers back at
  /// their positions, all in one command group. The layer objects stay
  /// attached; their JSON is what goes back to the map.
  Future<void> _replaceTileSource(
    String id,
    Map<String, Object?> specification,
  ) async {
    final all = layers.toList();
    bool usesSource(StyleLayer layer) => layer.toJson()['source'] == id;
    final discarding = _map.discarding;
    late final Future<void> added;
    batch(() {
      for (final layer in all.where(usesSource)) {
        discarding.removeStyleLayer(layer.id);
      }
      discarding.removeStyleSource(id);
      added = _map.addStyleSourceJson(id, specification);
      // From the top, so that the layer above each one is already back.
      for (var index = all.length - 1; index >= 0; index--) {
        if (!usesSource(all[index])) continue;
        discarding.addStyleLayerJson(
          all[index].toJson(),
          beforeLayerId: index + 1 < all.length ? all[index + 1].id : null,
        );
      }
    });
    await added;
    await refreshAttributions();
  }

  @override
  void setFeatureState(FeatureRef feature, Map<String, Object?> state) =>
      _map.discarding.setFeatureState(feature.toMln(), state);

  @override
  void removeFeatureState(
    String sourceId, {
    String? sourceLayer,
    Object? id,
    String? key,
  }) {
    final selector = id == null
        ? mln.FeatureStateSelector(
            sourceId: sourceId,
            sourceLayerId: sourceLayer ?? '',
          )
        : FeatureRef(
            sourceId: sourceId,
            id: id,
            sourceLayer: sourceLayer,
          ).toMln();
    _map.discarding.removeFeatureState(selector.copyWith(stateKey: key ?? ''));
  }

  @override
  void setGlobalStateProperty(String name, Object? value) =>
      _map.discarding.setGlobalStateProperty(name, value);

  @override
  void setLight(Map<String, Object?> json) =>
      _map.discarding.setStyleLightJson(json);

  /// Sets the duration and delay. The C API sets every option a call leaves
  /// out to its default, so this turns placement transitions on.
  @override
  void setTransition(StyleTransition transition) {
    onTransitionOptionsSet?.call();
    _map.discarding.setStyleTransitionOptions(
      mln.StyleTransitionOptions(
        durationMs: transition.duration.inMicroseconds / 1000,
        delayMs: transition.delay.inMicroseconds / 1000,
      ),
    );
  }

  @override
  Future<void> addImage(
    String id,
    Uint8List bytes, {
    double pixelRatio = 1,
    StyleImageOptions options = const StyleImageOptions(),
  }) async {
    if (_replaced) return;
    final image = await _decodeImage(bytes);
    try {
      await addImageFromUiImage(
        id: id,
        image: image,
        pixelRatio: pixelRatio,
        options: options,
      );
    } finally {
      image.dispose();
    }
  }

  /// Decodes the first frame of the encoded image [bytes].
  static Future<ui.Image> _decodeImage(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      return (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
  }

  /// The pixels of [image] in the form the C API takes.
  static Future<mln.PremultipliedRgba8Image> _premultipliedImage(
    ui.Image image,
    String id,
  ) async {
    // rawRgba is premultiplied RGBA8.
    final data = await image.toByteData();
    if (data == null) {
      throw StateError('Failed to read the pixels of the image "$id".');
    }
    return mln.PremultipliedRgba8Image(
      width: image.width,
      height: image.height,
      stride: image.width * 4,
      pixels: Uint8List.sublistView(data),
    );
  }

  @override
  Future<void> addImageFromUiImage({
    required String id,
    required ui.Image image,
    double pixelRatio = 1,
    StyleImageOptions options = const StyleImageOptions(),
  }) async {
    if (_replaced) return;
    final pixels = await _premultipliedImage(image, id);
    // A new style can be set on the map while the pixels are read.
    if (_replaced) return;
    await _map.setStyleImage(id, pixels, options: options.toMln(pixelRatio));
  }

  @override
  Future<void> removeImage(String id) async {
    // The image of a style that went away: the id may be taken on the style
    // that replaced it.
    if (_replaced) return;
    await _checkUnlessMissing(_map.removeStyleImage(id));
  }

  @override
  Future<bool> hasImage(String id) async {
    if (_replaced) return false;
    return await _map.getStyleImage(id) != null;
  }

  @override
  Future<StyleImage?> getImage(String id) async {
    if (_replaced) return null;
    return (await _map.getStyleImage(id))?.toStyleImage();
  }

  @override
  Future<void> updateImage(String id, Uint8List bytes) async {
    if (_replaced) return;
    final image = await _decodeImage(bytes);
    try {
      await updateImageFromUiImage(id: id, image: image);
    } finally {
      image.dispose();
    }
  }

  /// The C API replaces an image of the same id, so this sets it again with
  /// the pixel ratio and options it has.
  @override
  Future<void> updateImageFromUiImage({
    required String id,
    required ui.Image image,
  }) async {
    if (_replaced) return;
    final old = await _map.getStyleImage(id);
    if (old == null) throw StateError('The style has no image "$id".');
    if (old.width != image.width || old.height != image.height) {
      throw ArgumentError('The image "$id" is ${old.width} × ${old.height}.');
    }
    final pixels = await _premultipliedImage(image, id);
    if (_replaced) return;
    await _map.setStyleImage(
      id,
      pixels,
      options: mln.StyleImageOptions(
        pixelRatio: old.pixelRatio,
        sdf: old.sdf,
        stretchX: old.stretchX,
        stretchY: old.stretchY,
        content: old.content,
        textFitWidth: old.textFitWidth,
        textFitHeight: old.textFitHeight,
        keepUnused: old.keepUnused,
      ),
    );
  }

  /// Removing what the style lacks is not an error on other platforms.
  Future<void> _checkUnlessMissing(
    Future<mln.CommandCompletion> command,
  ) async {
    try {
      await command;
    } on mln.MaplibreException catch (error) {
      if (error.status != mln.Status.notFound) rethrow;
    }
  }

  /// Reads what the sources of the map learned from their TileJSON into
  /// [sources], and refreshes the cached attributions.
  Future<List<String>> refreshAttributions() async {
    if (_replaced) return _cachedAttributions;
    final infos = await _map.listStyleSources();
    if (_replaced) return _cachedAttributions;
    for (final info in infos) {
      if (info.tileJson case final tileJson?) {
        final bounds = info.bounds;
        sources.applyTileJson(
          info.id,
          attribution: info.attribution,
          minZoom: tileJson.minZoom,
          maxZoom: tileJson.maxZoom,
          bounds: bounds == null
              ? null
              : [
                  bounds.southwest.longitude,
                  bounds.southwest.latitude,
                  bounds.northeast.longitude,
                  bounds.northeast.latitude,
                ],
        );
      }
    }
    final attributions = List<String>.unmodifiable([
      for (final info in infos)
        if (info.attribution.isNotEmpty) info.attribution,
    ]);
    if (listEquals(attributions, _cachedAttributions)) {
      return _cachedAttributions;
    }
    _cachedAttributions = attributions;
    if (!_disposed) notifyAttributionsChanged();
    return attributions;
  }

  @override
  List<String> get attributions => _cachedAttributions;

  /// MapLibre Native has only Mercator, so the map stays on it.
  @override
  void setProjection(Expression<MapProjection> projection) {
    if (projection case Literal(value: MapProjection.mercator)) return;
    if (_warnedProjection) return;
    _warnedProjection = true;
    debugPrint(
      'maplibre: projections other than Mercator are only supported on web; '
      'the map stays on Mercator.',
    );
  }

  static var _warnedProjection = false;

  @override
  void dispose() {
    _disposed = true;
    _cachedAttributions = const [];
    // The collections take no further change, and forget the style.
    markReplaced();
    layers.dispose();
    sources.dispose();
    super.dispose();
  }
}
