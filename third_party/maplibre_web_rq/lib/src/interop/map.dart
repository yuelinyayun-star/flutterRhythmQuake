part of 'interop.dart';

/// The JavaScript MapLibre Map object.
@JS('Map')
extension type JsMap._(Camera _) implements Camera {
  /// Create a new MapLibre map.
  external JsMap(MapOptions options);

  /// Register a callback.
  ///
  /// https://github.com/maplibre/maplibre-gl-js/blob/76410880f81de2582be073bc2d730b3f4b8f254d/src/ui/map.ts#L1383
  external void on(String type, JSExportedDartFunction listener);

  /// Register a one-time callback.
  ///
  /// https://github.com/maplibre/maplibre-gl-js/blob/02103f820a524ed359d94a81015e2d8e966f2c2a/src/ui/map.ts#L1593
  external void once(String type, JSExportedDartFunction listener);

  /// Remove a callback that [on] registered.
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#off
  external void off(String type, JSExportedDartFunction listener);

  /// https://github.com/maplibre/maplibre-gl-js/blob/76410880f81de2582be073bc2d730b3f4b8f254d/src/ui/map.ts#L1685
  external void setStyle(JSAny style, [StyleSwapOptions? options]);

  /// https://github.com/maplibre/maplibre-gl-js/blob/41e5b32f5bd6264cbc4a8b38210ec6a410152259/src/ui/map.ts#L1935
  external void addSource(String id, SourceSpecification source);

  /// https://github.com/maplibre/maplibre-gl-js/blob/41e5b32f5bd6264cbc4a8b38210ec6a410152259/src/ui/map.ts#L2412
  external void addLayer(JSAny layer, [String? beforeId]);

  /// Convert a coordinate to a screen location.
  ///
  /// https://github.com/maplibre/maplibre-gl-js/blob/41e5b32f5bd6264cbc4a8b38210ec6a410152259/src/ui/map.ts#L1160
  external Point project(LngLat lngLat);

  /// Convert a screen location to a coordinate.
  ///
  /// https://github.com/maplibre/maplibre-gl-js/blob/41e5b32f5bd6264cbc4a8b38210ec6a410152259/src/ui/map.ts#L1178
  external LngLat unproject(Point point);

  /// Get the [HTMLElement] of the map.
  ///
  /// https://github.com/maplibre/maplibre-gl-js/blob/41e5b32f5bd6264cbc4a8b38210ec6a410152259/src/ui/map.ts#L2891
  external HTMLElement getContainer();

  /// Get the JS canvas of the map.
  ///
  /// https://github.com/maplibre/maplibre-gl-js/blob/41e5b32f5bd6264cbc4a8b38210ec6a410152259/src/ui/map.ts#L2919
  external HTMLCanvasElement getCanvas();

  /// Manually trigger a resize of the map to fit the size of the screen.
  external void resize();

  /// Renders the map right away, instead of in the next animation frame.
  external void redraw();

  /// Clean up and release all internal JS resources associated with this map.
  external void remove();

  /// Returns the map's geographical centerpoint.
  external LngLat getCenter();

  /// Returns the map's current zoom level.
  external num getZoom();

  /// Returns the map's current bearing. The bearing is the compass direction
  /// that is "up"; for example, a bearing of 90° orients the map so that
  /// east is up.
  external num getBearing();

  /// Returns the map's current pitch / tilt.
  external num getPitch();

  /// Returns the map's current roll in degrees.
  external num getRoll();

  /// Returns the map's current padding.
  external PaddingOptions getPadding();

  /// Returns the map's geographical bounds. When the bearing or pitch is
  /// non-zero, the visible region is not an axis-aligned rectangle, and the
  /// result is the smallest bounds that encompasses the visible region.
  external LngLatBounds getBounds();

  /// Removes the layer with the given ID from the map's style.
  external void removeLayer(String id);

  /// Removes the source with the given ID from the map's style.
  external void removeSource(String id);

  /// Add an image to the map.
  ///
  /// https://github.com/maplibre/maplibre-gl-js/blob/42ecfef53c25150227256bb0b5daa29af6efd9e7/src/ui/map.ts#L2530-L2531
  external void addImage(
    String id,
    JSObject image, [
    StyleImageMetadata? options,
  ]);

  /// Remove an image from the map by its id.
  external void removeImage(String id);

  /// Whether the style has the image [id].
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#hasimage
  external bool hasImage(String id);

  /// The image [id] of the style, or null if it has none.
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#getimage
  external StyleImage? getImage(String id);

  /// Replaces the pixels of the image [id] with [image] of the same size.
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#updateimage
  @JS('updateImage')
  external void updateStyleImage(String id, JSObject image);

  /// Sets the function that the map awaits for a missing image before it
  /// gives up on it, or removes it with null.
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#setmissingstyleimageresolver
  external void setMissingStyleImageResolver(JSFunction? resolver);

  /// Update the min zoom level.
  external void setMinZoom(double? minZoom);

  /// Update the max zoom level.
  external void setMaxZoom(double? maxZoom);

  /// Update the min camera pitch / tilt.
  external void setMinPitch(double? minPitch);

  /// Update the max camera pitch / tilt.
  external void setMaxPitch(double? maxPitch);

  /// The milliseconds that symbol placement changes fade over, 300 by
  /// default. gl-js only takes it as the `fadeDuration` option and keeps it
  /// in a private field, which it reads on every frame it renders. Null if a
  /// gl-js version has no such field.
  @JS('_fadeDuration')
  external num? get fadeDuration;
  @JS('_fadeDuration')
  external set fadeDuration(num value);

  /// Whether the map outlines each tile and labels it with its id.
  external bool get showTileBoundaries;
  external set showTileBoundaries(bool value);

  /// Whether the map draws the collision boxes of symbol placement.
  external bool get showCollisionBoxes;
  external set showCollisionBoxes(bool value);

  /// Whether the map shades each pixel by how often it was drawn.
  external bool get showOverdrawInspector;
  external set showOverdrawInspector(bool value);

  /// Update the maximum bounding box of the map camera.
  external void setMaxBounds(LngLatBounds? maxBounds);

  /// Merges [state] into the feature state of the feature [feature], an
  /// object of `source`, `sourceLayer` and `id`.
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#setfeaturestate
  external void setFeatureState(JSObject feature, JSAny state);

  /// Removes the feature state that [target] selects, or only its [key].
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#removefeaturestate
  external void removeFeatureState(JSObject target, [String? key]);

  /// Sets the global state property [name]; null resets it to the style's
  /// default.
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#setglobalstateproperty
  external void setGlobalStateProperty(String name, JSAny? value);

  /// Replaces the light of the style.
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#setlight
  external void setLight(JSAny light);

  /// The internal style object of gl-js, which the style controller needs for
  /// the style's transition: gl-js reads `style.stylesheet.transition` on
  /// every frame and has no setter for it.
  @JS('style')
  external JSObject? get styleObject;

  /// Update the used projection.
  ///
  /// https://maplibre.org/maplibre-style-spec/projection/
  external void setProjection(ProjectionSpecification projection);

  /// Get a Source by its id.
  external SourceSpecification? getSource(String id);

  /// Sets the value of a paint property of the layer [layerId].
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#setpaintproperty
  external void setPaintProperty(String layerId, String name, JSAny? value);

  /// Sets the value of a layout property of the layer [layerId].
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#setlayoutproperty
  external void setLayoutProperty(String layerId, String name, JSAny? value);

  /// Sets the filter of the layer [layerId].
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#setfilter
  external void setFilter(String layerId, JSAny? filter);

  /// Sets the zoom range of the layer [layerId].
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#setlayerzoomrange
  external void setLayerZoomRange(
    String layerId,
    double minZoom,
    double maxZoom,
  );

  /// Moves the layer [id] below the layer [beforeId], or to the top.
  ///
  /// https://maplibre.org/maplibre-gl-js/docs/API/classes/Map/#movelayer
  external void moveLayer(String id, [String? beforeId]);

  /// Get the loaded style.
  external StyleSpecification? getStyle();

  /// Returns an array of MapGeoJSONFeature objects representing visible
  /// features that satisfy the query parameters.
  external JSArray<MapGeoJSONFeature> queryRenderedFeatures(
    Point jsPoint,
    JSAny? options,
  );

  /// Returns an array of MapGeoJSONFeature objects representing visible
  /// features that satisfy the query parameters.
  @JS('queryRenderedFeatures')
  external JSArray<MapGeoJSONFeature> queryRenderedFeaturesRect(
    JSArray<Point> rect,
    JSAny? options,
  );

  /// Returns the features of the source [sourceId] that satisfy [options].
  external JSArray<MapGeoJSONFeature> querySourceFeatures(
    String sourceId,
    JSAny? options,
  );

  /// Returns the features anywhere in the map that satisfy [options].
  @JS('queryRenderedFeatures')
  external JSArray<MapGeoJSONFeature> queryRenderedFeaturesAll(JSAny? options);
}

/// Anonymous MapOptions for the MapLibre JavaScript [JsMap].
@anonymous
@JS()
extension type MapOptions._(JSObject _) implements JSObject {
  /// Create a new JS [MapOptions] object.
  external factory MapOptions({
    required JSAny style,
    required JSObject container,
    required bool attributionControl,
    bool? interactive,
    JSFunction? transformRequest,
  });

  /// The CSS font-family list that draws CJK ideographs, kana and Hangul
  /// locally, or `false` or an empty string for the style's glyphs; gl-js
  /// defaults to `sans-serif`.
  external JSAny? get localIdeographFontFamily;
  external set localIdeographFontFamily(JSAny? value);
}

/// The request that a `transformRequest` callback returns.
@anonymous
@JS()
extension type RequestParameters._(JSObject _) implements JSObject {
  /// Create a new JS [RequestParameters] object.
  external factory RequestParameters({required String url, JSAny? headers});
}

/// The specifications of map sources.
@anonymous
@JS()
extension type SourceSpecification._(JSObject _) implements JSObject {
  /// The default constructor for a [SourceSpecification].
  external SourceSpecification({required String type});

  /// Create a new image source.
  external factory SourceSpecification.image({
    required String type,
    required String url,
    required JSAny coordinates,
  });

  /// Create a new video source.
  external factory SourceSpecification.video({
    required String type,
    required JSAny urls,
    required JSAny coordinates,
  });

  /// The type of the source, such as `geojson`.
  external String get type;

  /// Used to update the data of a GeoJSON source.
  external void setData(JSAny data);

  /// The zoom level at which a cluster of a GeoJSON source expands.
  external JSPromise<JSNumber> getClusterExpansionZoom(int clusterId);

  /// The children of a cluster of a GeoJSON source.
  external JSPromise<JSArray<GeoJSONFeature>> getClusterChildren(int clusterId);

  /// The points of a cluster of a GeoJSON source.
  external JSPromise<JSArray<GeoJSONFeature>> getClusterLeaves(
    int clusterId,
    int limit,
    int offset,
  );

  /// Used to update the corners of an image source.
  external void setCoordinates(JSAny coordinates);

  /// Used to update the tile URLs of a raster or vector source.
  external void setTiles(JSAny tiles);

  /// Used to update the TileJSON URL of a raster or vector source.
  external void setUrl(String url);

  /// Used to load a new image into an image source.
  external void updateImage(UpdateImageOptions options);
}

/// The options of [SourceSpecification.updateImage].
@anonymous
@JS()
extension type UpdateImageOptions._(JSObject _) implements JSObject {
  /// Options that load the image from [url] and keep the coordinates.
  external factory UpdateImageOptions({required String url});
}

/// The specifications of map layers.
@anonymous
@JS()
extension type LayerSpecification._(JSObject _) implements JSObject {
  /// Get the layer id.
  external String id;
}

/// Raw image data used by [JsMap.addImage], RGBA8 without premultiplied
/// alpha.
///
/// https://github.com/maplibre/maplibre-gl-js/blob/42ecfef53c25150227256bb0b5daa29af6efd9e7/src/style/style_image.ts#L92-L93
@anonymous
@JS()
extension type ImageSpecification._(JSObject _) implements JSObject {
  /// Create a new [ImageSpecification] object.
  external ImageSpecification({
    required int width,
    required int height,
    required JSUint8Array data,
  });
}

/// An image of the style, as [JsMap.getImage] returns it.
///
/// https://maplibre.org/maplibre-gl-js/docs/API/type-aliases/StyleImage/
extension type StyleImage._(JSObject _) implements JSObject {
  /// The pixels of the image.
  external RgbaImage get data;

  /// The number of image pixels per logical pixel.
  external num get pixelRatio;

  /// Whether the image is a signed distance field.
  external bool? get sdf;

  /// The ranges of x positions that stretch.
  external JSArray<JSArray<JSNumber>>? get stretchX;

  /// The ranges of y positions that stretch.
  external JSArray<JSArray<JSNumber>>? get stretchY;

  /// The left, top, right and bottom of the part that text fits into.
  external JSArray<JSNumber>? get content;

  /// How the image fits the width of the text.
  external String? get textFitWidth;

  /// How the image fits the height of the text.
  external String? get textFitHeight;
}

/// The pixels of a [StyleImage], RGBA8 without premultiplied alpha.
extension type RgbaImage._(JSObject _) implements JSObject {
  /// The width in pixels.
  external int get width;

  /// The height in pixels.
  external int get height;

  /// The RGBA bytes, row by row from the top.
  external JSUint8Array get data;
}

/// The style's image metadata
///
/// https://github.com/maplibre/maplibre-gl-js/blob/42ecfef53c25150227256bb0b5daa29af6efd9e7/src/style/style_image.ts#L58-L59
@anonymous
@JS()
extension type StyleImageMetadata._(JSObject _) implements JSObject {
  /// Create a new [StyleImageMetadata] object.
  external StyleImageMetadata({
    /// The ratio of pixels in the image to physical pixels on the screen
    double? pixelRatio,

    /// Whether the image should be interpreted as an SDF image
    bool? sdf,
  });
}

/// Projection used by [JsMap.setProjection].
///
/// Defaults to mercator. Supports interpolate expressions.
@anonymous
@JS()
extension type ProjectionSpecification._(JSObject _) implements JSObject {
  /// Create a new [ProjectionSpecification] object.
  external ProjectionSpecification({
    /// The projection definition type. Can be specified as a string, a
    /// transition state, or an expression.
    required JSAny type,
  });
}

/// StyleSwapOptions
///
/// https://github.com/maplibre/maplibre-gl-js/blob/76410880f81de2582be073bc2d730b3f4b8f254d/src/style/style.ts#L159
@anonymous
@JS()
extension type StyleSwapOptions._(JSObject _) implements JSObject {
  /// Create a new [StyleSwapOptions] object.
  external StyleSwapOptions({
    /// If false, force a 'full' update, removing the current style
    /// and building the given one instead of attempting a diff-based update.
    bool? diff,
  });
}
