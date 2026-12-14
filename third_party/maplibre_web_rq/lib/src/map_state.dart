import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data' show Uint8ClampedList, Uint8List;
import 'dart:ui';
import 'dart:ui' as ui;
import 'dart:ui_web';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:maplibre_platform_interface/maplibre_platform_interface.dart';
import 'package:maplibre_web/src/camera_padding_reset.dart';
import 'package:maplibre_web/src/extensions.dart';
import 'package:maplibre_web/src/frame_sync.dart';
import 'package:maplibre_web/src/interop/interop.dart' as interop;
import 'package:maplibre_web/src/interop/json.dart';
import 'package:maplibre_web/src/loader.dart';
import 'package:maplibre_web/src/mercator_pan.dart';
import 'package:web/web.dart' hide PointerEvent;

part 'style_controller.dart';

/// Matches a CSS font-family list without names: only commas, quotes and
/// whitespace.
final _noFontNames = RegExp(r'''^[\s,'"]*$''');

/// The web specific implementation of the [MapLibreMap] widget.
final class MapLibreMapStateWeb extends MapLibreMapState {
  late HTMLDivElement _htmlElement;
  late interop.JsMap _map;

  /// The milliseconds that label placement changes fade over while their
  /// transitions are on: the map's own value, read once [_map] exists.
  late num _placementFadeDuration;

  /// maplibre-gl-js is loaded, so the platform view can create [_map].
  var _jsLoaded = false;

  /// The platform view created [_map].
  var _mapCreated = false;

  /// The running [animateCamera], whose moves carry its id.
  _WebCameraAnimation? _animation;
  var _animationIds = 0;
  final _cameraPaddingReset = CameraPaddingReset();
  bool _nextGestureCausedByController = false;

  /// The attributions that the widgets in [MapLibreMap.children] last saw.

  /// A gesture or its fling moves the camera; [_gestureMoveStarted] once it
  /// has reported the start of the move.
  var _gestureMoving = false;
  var _gestureMoveStarted = false;

  /// The next camera move comes from a scroll wheel or double tap.
  var _nextMoveByUser = false;

  /// Camera writes that only work out a gesture's target camera, and that
  /// the camera events don't report.
  var _silentCamera = false;

  /// A pointer that may open the browser's context menu went down on the
  /// map, which rotates and tilts with it instead.
  var _suppressContextMenu = false;
  Timer? _contextMenuTimer;
  late final JSFunction _onContextMenu = ((Event event) {
    if (!_suppressContextMenu) return;
    _suppressContextMenu = false;
    event.preventDefault();
  }).toJS;

  @override
  late final GestureCameraSink gestureCamera =
      FrameAlignedGestureCamera.isNeeded
      ? FrameAlignedGestureCamera(_WebGestureCamera(this))
      : _WebGestureCamera(this);

  /// Get the [MapOptions] from [MapLibreMap.options].
  @override
  MapOptions get options => widget.options;

  @override
  StyleControllerWeb? style;

  /// Completes with [style] once the style that loads has loaded, and is
  /// replaced by [_setStyle] while another style loads.
  var _styleReady = Completer<StyleControllerWeb>();

  /// The [MapLibreMap.resolveStyleImage] calls in progress, by the
  /// [_styleReady] of their style and the image id.
  final _resolvingImages = <(Object, String), Future<void>>{};

  /// The images that gl-js is about to report for a style that was replaced
  /// while they resolved, with the number of reports to skip.
  final _replacedMissingImages = <String, int>{};

  /// Runs [MapLibreMap.resolveStyleImage] for [id]. Tiles ask for images
  /// before the style controller exists, and after setStyle until the new
  /// style loads, so this waits for the controller of the loading style.
  Future<void> _resolveStyleImage(String id) => _styleReady.future
      .then((style) {
        final resolve = effectiveWidget.resolveStyleImage;
        if (resolve == null || !mounted) return null;
        return resolve(style, id);
      })
      // gl-js ignores a failed resolver, so its error is reported here.
      .catchError((Object error, StackTrace stack) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stack,
            library: 'maplibre_web',
            context: ErrorDescription('while resolving the style image "$id"'),
          ),
        );
      });

  @override
  void initState() {
    platformViewRegistry.registerViewFactory(viewName, (
      int viewId, [
      dynamic params,
    ]) {
      _htmlElement = HTMLDivElement()
        ..style.padding = '0'
        ..style.margin = '0'
        ..style.height = '100%'
        ..style.width = '100%'
        // Flutter hit-tests every pointer and recognizes the gestures, so
        // widgets over the map keep theirs.
        ..style.pointerEvents = 'none';

      final mapOptions = interop.MapOptions(
        container: _htmlElement,
        style: _jsStyle(options.style),
        attributionControl: false,
        // MapGestureDetector handles the input.
        interactive: false,
        transformRequest: _transformRequest.toJS,
      );
      // gl-js draws the style's glyphs for `false`. A list without names,
      // such as `''`, would otherwise turn local drawing on with no font.
      final fontFamily = options.localIdeographFontFamily?.trim();
      mapOptions.localIdeographFontFamily =
          fontFamily == null || _noFontNames.hasMatch(fontFamily)
          ? false.toJS
          : fontFamily.toJS;
      _map = interop.JsMap(mapOptions);
      // gl-js's default if its private field is gone.
      _placementFadeDuration = _map.fadeDuration ?? 300;
      _mapCreated = true;

      document.body?.appendChild(_htmlElement);
      // Invoke the onMapCreated callback async to avoid getting it called
      // during the widget build.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // The map has the size of its platform view only now, so bounds are
        // fitted again for it.
        if (initialCamera case final CameraUpdateFit initCamera) {
          _resizeMap();
          _applyInitialCamera(initCamera);
        }
        effectiveWidget.onMapCreated?.call(this);
        _onLoadingStarted();
        setState(() => isInitialized = true);
      });
      _resizeMap();

      // set options
      _map.setMinZoom(options.minZoom);
      _map.setMaxZoom(options.maxZoom);
      _map.setMinPitch(options.minPitch);
      _map.setMaxPitch(options.maxPitch);
      _map.setMaxBounds(options.maxBounds?.toJs());
      _applyDebugOverlays(options.debugOverlays, const .none());
      // Without an initial camera, the map takes the style's camera once it
      // loads.
      if (initialCamera case final initCamera?) {
        _applyInitialCamera(initCamera);
      }

      // add callbacks
      // style.load, not load: load waits for the tiles of the first viewport,
      // and those wait for the images of the resolver, which waits for the
      // style controller.
      _map.on(
        interop.MapEventType.styleLoad,
        (JSAny _) {
          _onStyleLoaded();
        }.toJS,
      );
      _map.on(
        interop.MapEventType.data,
        (interop.MapDataEvent event) {
          if (event.dataType == 'source' &&
              event.sourceDataType == 'metadata') {
            if (event.sourceId case final sourceId?) {
              effectiveWidget.onSourceChanged?.call(
                MapEventSourceChanged(sourceId: sourceId),
              );
            }
          }
          // The events on which the gl-js attribution control updates.
          if (event.dataType == 'style' ||
              event.sourceDataType == 'metadata' ||
              event.sourceDataType == 'visibility') {
            style?.checkAttributions();
          }
          if (event.sourceDataType == 'metadata') style?.refreshTileJson();
        }.toJS,
      );
      _map.on(
        interop.MapEventType.idle,
        (interop.MapMouseEvent event) {
          effectiveWidget.onIdle?.call(const MapEventIdle());
          if (_loading) {
            _loading = false;
            effectiveWidget.onLoadingFinished?.call(
              const MapEventLoadingFinished(),
            );
          }
        }.toJS,
      );
      _map.on(
        interop.MapEventType.error,
        (interop.MapErrorEvent event) {
          final error = event.error;
          final message = switch (error) {
            final error? => (error as interop.JsError).message ?? '$error',
            null => 'Unknown error',
          };
          final sourceId = event.sourceId;
          final onError = effectiveWidget.onError;
          if (onError == null) {
            debugPrint('maplibre_web: $message');
            return;
          }
          onError(
            MapEventError(
              kind: sourceId == null ? MapErrorKind.other : MapErrorKind.source,
              message: message,
              sourceId: sourceId,
            ),
          );
        }.toJS,
      );
      // gl-js awaits the resolver, then fires styleimagemissing for the
      // images that are still missing.
      _map.setMissingStyleImageResolver(
        ((String id) {
          if (effectiveWidget.resolveStyleImage == null) return null;
          // gl-js asks once per tile batch, so the requests of one image share
          // a resolve, until it completes or the style changes.
          final ready = _styleReady;
          final styleObject = _map.styleObject;
          final key = (ready, id);
          final resolving = _resolvingImages[key] ??= _resolveStyleImage(id)
              .whenComplete(() {
                // Not returned: whenComplete would wait for this very future.
                _resolvingImages.remove(key);
              });
          return resolving.then((_) {
            // gl-js reports the image right after this request, also when
            // the style was replaced meanwhile, as a diffed setStyle keeps
            // its style object. The image of a replaced style isn't reported.
            // A style rebuilt from scratch is a new style object, and the
            // report of the old one never reaches the map.
            if (ready != _styleReady &&
                _map.styleObject == styleObject &&
                !_map.hasImage(id)) {
              _replacedMissingImages.update(
                id,
                (count) => count + 1,
                ifAbsent: () => 1,
              );
            }
          }).toJS;
        }).toJS,
      );
      _map.on(
        interop.MapEventType.styleImageMissing,
        (interop.MapStyleImageMissingEvent event) {
          final id = event.id;
          switch (_replacedMissingImages[id]) {
            case null:
              break;
            case 1:
              _replacedMissingImages.remove(id);
              return;
            case final count:
              _replacedMissingImages[id] = count - 1;
              return;
          }
          effectiveWidget.onStyleImageMissing?.call(
            MapEventStyleImageMissing(id: id),
          );
        }.toJS,
      );
      _map.on(
        interop.MapEventType.webglContextLost,
        (interop.MapLibreEvent event) {
          effectiveWidget.onContextLost?.call(const MapEventContextLost());
        }.toJS,
      );
      _map.on(
        interop.MapEventType.webglContextRestored,
        (interop.MapLibreEvent event) {
          effectiveWidget.onContextRestored?.call(
            const MapEventContextRestored(),
          );
        }.toJS,
      );
      _map.on(
        interop.MapEventType.projectionTransition,
        (interop.MapProjectionEvent event) {
          final projection = event.newProjection.dartify();
          effectiveWidget.onProjectionChanged?.call(
            MapEventProjectionChanged(
              // gl-js reports a globe that shows Mercator at the current
              // zoom level as `globe-mercator`.
              projection: switch (projection) {
                'globe' => MapProjection.globe,
                'vertical-perspective' => MapProjection.verticalPerspective,
                _ => MapProjection.mercator,
              },
            ),
          );
        }.toJS,
      );
      _updateRenderListener();
      _map.on(
        interop.MapEventType.moveStart,
        (interop.MapLibreEvent event) {
          if (!_cameraPaddingReset.shouldForward(event)) return;
          if (_silentCamera) return;
          // A gesture moves the camera in many steps but reports one move.
          if (_gestureMoving) {
            if (_gestureMoveStarted) return;
            _gestureMoveStarted = true;
          }
          final CameraChangeReason reason;
          if (_gestureMoving || _nextMoveByUser) {
            _nextMoveByUser = false;
            reason = CameraChangeReason.gesture;
          } else if (_nextGestureCausedByController) {
            _nextGestureCausedByController = false;
            reason = CameraChangeReason.programmatic;
          } else {
            reason = CameraChangeReason.map;
          }
          _moveReason = reason;
          _report(
            () => effectiveWidget.onCameraMoveStart?.call(
              MapEventCameraMoveStart(reason: reason),
            ),
          );
        }.toJS,
      );
      _map.on(
        interop.MapEventType.move,
        (interop.MapLibreEvent event) {
          if (!_cameraPaddingReset.shouldForward(event)) return;
          if (_silentCamera) return;
          final mapCamera = getCamera();
          setState(() => camera = mapCamera);
          final reason = _moveReason;
          _report(
            () => effectiveWidget.onCameraMove?.call(
              MapEventCameraMove(camera: mapCamera, reason: reason),
            ),
          );
        }.toJS,
      );
      _map.on(
        interop.MapEventType.moveEnd,
        (interop.MapLibreEvent event) {
          if (!_cameraPaddingReset.shouldForward(event)) return;
          final animation = _animation;
          if (animation != null &&
              _CameraAnimationEventData._(event).flutterMapLibreAnimation ==
                  animation.id) {
            _endAnimation(CameraAnimationResult.completed);
          }
          if (_silentCamera || _gestureMoving) return;
          _onCameraMoveEnd();
        }.toJS,
      );

      return _htmlElement;
    });
    document.addEventListener('contextmenu', _onContextMenu);
    super.initState();
    _jsLoaded = isMapLibreGlJsLoaded;
    if (_jsLoaded) return;
    loadMapLibreGlJs().then(
      (_) {
        if (mounted) setState(() => _jsLoaded = true);
      },
      onError: (Object error, StackTrace stackTrace) =>
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'maplibre_web',
              context: ErrorDescription('while loading maplibre-gl-js'),
            ),
          ),
    );
  }

  /// Draws a frame and reads the canvas it was drawn in, scaled when
  /// another pixel ratio was asked for.
  @override
  Future<Uint8List?> takeSnapshot({double? pixelRatio}) async {
    assert(
      pixelRatio == null || (pixelRatio > 0 && pixelRatio.isFinite),
      'pixelRatio must be finite and > 0',
    );
    // A capture from MapLibreMap.onRenderFrame reads the canvas of the frame
    // being reported. Any other capture draws a frame, but gl-js reports
    // camera, idle and load events from inside a frame, where a redraw
    // starts a frame within the frame and throws, so it first waits for a
    // microtask, which runs once gl-js has returned.
    final inFrame = _reportingFrame;
    if (!inFrame) await Future<void>.value();
    if (!mounted || !_mapCreated) return null;
    // context.size throws for a map that has yet to be laid out, which a
    // map that is built off screen has not been.
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || box.size.isEmpty) return null;
    final size = box.size;
    final ratio = pixelRatio ?? MediaQuery.devicePixelRatioOf(context);
    // The same size as a capture of the map's layer on the other platforms.
    final width = (size.width * ratio).ceil();
    final height = (size.height * ratio).ceil();
    // The browser clears the canvas of the map once it has shown the frame,
    // so the map draws one here and the pixels are copied below, in the same
    // task: an await before the copy would read a canvas that was cleared.
    // Drawing a frame from onRenderFrame would report it and call back here.
    if (!inFrame) _map.redraw();
    final canvas = _map.getCanvas();
    // The canvas has the resolution the browser draws the map in, so it is
    // scaled for another pixel ratio.
    if (width == canvas.width && height == canvas.height) return _png(canvas);
    final scaled = (document.createElement('canvas') as HTMLCanvasElement)
      ..width = width
      ..height = height;
    (scaled.getContext('2d')! as CanvasRenderingContext2D).drawImage(
      canvas,
      0,
      0,
      width,
      height,
    );
    final png = await _png(scaled);
    // Releases the pixels of the canvas now rather than at a collection.
    scaled
      ..width = 0
      ..height = 0;
    return png;
  }

  /// The pixels of [canvas], encoded as a PNG image. `toBlob` copies them
  /// when it is called and encodes them off the main thread, where
  /// `toDataURL` would encode on it and go through base64.
  static Future<Uint8List?> _png(HTMLCanvasElement canvas) async {
    final encoded = Completer<Blob?>();
    void onEncoded(Blob? blob) => encoded.complete(blob);
    canvas.toBlob(onEncoded.toJS, 'image/png');
    final blob = await encoded.future;
    if (blob == null) return null;
    final buffer = await blob.arrayBuffer().toDart;
    return buffer.toDart.asUint8List();
  }

  @override
  Widget buildPlatformWidget(BuildContext context) => Listener(
    behavior: HitTestBehavior.opaque,
    onPointerDown: _onPointerDown,
    onPointerUp: _onPointerEnd,
    onPointerCancel: _onPointerEnd,
    // An opaque platform view joins the gesture arena first and wins every
    // pointer the arena sweeps, as a single tap is, so taps would never reach
    // the map's gesture detector.
    // The platform view creates the map, which needs maplibre-gl-js.
    child: _jsLoaded
        ? HtmlElementView(
            viewType: viewName,
            hitTestBehavior: PlatformViewHitTestBehavior.transparent,
          )
        : const SizedBox.expand(),
  );

  /// The browser opens its context menu for a right click, or Ctrl + click
  /// on macOS, which rotate and tilt the map instead.
  void _onPointerDown(PointerDownEvent event) {
    _contextMenuTimer?.cancel();
    _suppressContextMenu =
        event.kind == PointerDeviceKind.mouse &&
        (event.buttons & kSecondaryMouseButton != 0 ||
            HardwareKeyboard.instance.isControlPressed);
  }

  /// Some platforms open the context menu on the release.
  void _onPointerEnd(PointerEvent _) {
    _contextMenuTimer?.cancel();
    _contextMenuTimer = Timer(
      const Duration(milliseconds: 500),
      () => _suppressContextMenu = false,
    );
  }

  /// Applies [MapLibreNetwork] to a request, read anew for each one, so
  /// that changes reach the maps that exist. Returns undefined to leave the
  /// request as it is.
  static interop.RequestParameters? _transformRequest(
    String url,
    String? resourceType,
  ) {
    final kind = resourceType.toMapResourceKind();
    final transformed = MapLibreNetwork.transformUrl(url, kind);
    final headers = MapLibreNetwork.headersFor(transformed, kind);
    if (transformed == url && headers == null) return null;
    // A `headers: null` makes fetch throw, so it is left out without
    // headers.
    if (headers == null) return interop.RequestParameters(url: transformed);
    return interop.RequestParameters(
      url: transformed,
      headers: headers.jsify(),
    );
  }

  void _resizeMap() {
    final jsContainer = _map.getContainer();
    final jsCanvas = _map.getCanvas();
    final matchWidth = jsCanvas.clientWidth == jsContainer.clientWidth;
    final matchHeight = jsCanvas.clientHeight == jsContainer.clientHeight;
    if (matchWidth && matchHeight) return;
    _map.resize();
  }

  @override
  void dispose() {
    _endAnimation(CameraAnimationResult.cancelled);
    document.removeEventListener('contextmenu', _onContextMenu);
    _contextMenuTimer?.cancel();
    // Pending annotation work must not reach the map once it is gone.
    detachAnnotations();
    style?.dispose();
    if (_mapCreated) {
      _map.remove();
      _htmlElement.remove();
    }
    super.dispose();
  }

  /// maplibre-gl-js renders only when the map changes, and the browser skips
  /// hidden elements, so a hidden map costs little.
  @override
  bool get canPauseRendering => false;

  @override
  void didUpdateWidget(covariant MapLibreMap oldWidget) {
    // The map takes the options of the widget once it is created.
    if (!_mapCreated) return super.didUpdateWidget(oldWidget);
    if (options.minZoom != oldWidget.options.minZoom) {
      _map.setMinZoom(options.minZoom);
    }
    if (options.maxZoom != oldWidget.options.maxZoom) {
      _map.setMaxZoom(options.maxZoom);
    }
    if (options.minPitch != oldWidget.options.minPitch) {
      _map.setMinPitch(options.minPitch);
    }
    if (options.maxPitch != oldWidget.options.maxPitch) {
      _map.setMaxPitch(options.maxPitch);
    }
    if (options.maxBounds != oldWidget.options.maxBounds) {
      _map.setMaxBounds(options.maxBounds?.toJs());
    }
    _applyDebugOverlays(options.debugOverlays, oldWidget.options.debugOverlays);
    if (options.style != oldWidget.options.style) {
      _setStyle(options.style);
    } else if (options.globalState != oldWidget.options.globalState) {
      style?.applyGlobalState(options.globalState);
    }
    super.didUpdateWidget(oldWidget);
  }

  /// Sets the debug overlays that differ from [previous]. gl-js has no
  /// rendering stats overlay.
  void _applyDebugOverlays(
    MapDebugOverlays overlays,
    MapDebugOverlays previous,
  ) {
    if (overlays.tileBorders != previous.tileBorders) {
      _map.showTileBoundaries = overlays.tileBorders;
    }
    if (overlays.collisionBoxes != previous.collisionBoxes) {
      _map.showCollisionBoxes = overlays.collisionBoxes;
    }
    if (overlays.overdraw != previous.overdraw) {
      _map.showOverdrawInspector = overlays.overdraw;
    }
  }

  @override
  void didUpdateCallbacks() {
    if (_mapCreated) _updateRenderListener();
  }

  @override
  Geographic toLngLat(Offset screenLocation) =>
      _map.unproject(screenLocation.toJs()).toGeographic();

  @override
  List<Geographic> toLngLats(List<Offset> screenLocations) => screenLocations
      .map((offset) => _map.unproject(offset.toJs()).toGeographic())
      .toList(growable: false);

  @override
  Offset toScreenLocation(Geographic lngLat) =>
      _map.project(lngLat.toJs()).toOffset();

  @override
  List<Offset> toScreenLocations(List<Geographic> lngLats) => lngLats
      .map((lngLat) => _map.project(lngLat.toJs()).toOffset())
      .toList(growable: false);

  @override
  Future<void> moveCamera(CameraUpdate update) async {
    final target = _targetReplacing(update, CameraAnimationResult.cancelled);
    // A move stops a running animation, even if there is nowhere to move.
    if (target == null) return stopCamera();
    _nextGestureCausedByController = true;
    _map.jumpTo(target as interop.JumpToOptions);
  }

  /// Jumps to [camera] while the widget builds, so that GL JS draws it in
  /// the browser frame that shows this build: with multi-threaded skwasm,
  /// both show in the next browser frame, as GL JS draws a camera change
  /// made within a frame in the next one. CanvasKit and single-threaded
  /// skwasm show the build in the current browser frame, so GL JS redraws
  /// after the Flutter frame, still in the same browser frame. The redraw
  /// waits for the frame because it fires `render`, `load` and `idle`
  /// synchronously, whose callbacks must not run while the widget builds.
  @override
  void applyCamera(CameraPosition camera) {
    if (!_mapCreated) return;
    final target = _targetReplacing(
      camera.toCameraUpdate(),
      CameraAnimationResult.cancelled,
    );
    if (target == null) return;
    _nextGestureCausedByController = true;
    _applyingCamera = true;
    try {
      _map.jumpTo(target as interop.JumpToOptions);
    } finally {
      _applyingCamera = false;
    }
    if (FrameAlignedGestureCamera.isNeeded || _redrawScheduled) return;
    _redrawScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _redrawScheduled = false;
      if (mounted && _mapCreated) _map.redraw();
    });
  }

  @override
  Future<CameraAnimationResult> animateCamera(
    CameraUpdate update, {
    CameraAnimation animation = const CameraAnimation.ease(),
  }) async {
    // A later animation takes over, which completes the running one.
    final target = _targetReplacing(update, CameraAnimationResult.completed);
    if (target == null) return CameraAnimationResult.cancelled;
    target['easing'] = animation.curve.transform.toJS;
    switch (animation) {
      case CameraAnimationEase(:final duration):
        target['duration'] = (duration.inMicroseconds / 1000).toJS;
      case CameraAnimationFly(:final duration, :final speed, :final peakZoom):
        if (duration != null) {
          target['duration'] = (duration.inMicroseconds / 1000).toJS;
        }
        target['speed'] = speed.toJS;
        if (peakZoom != null) target['minZoom'] = peakZoom.toJS;
    }
    final run = _animation = _WebCameraAnimation(++_animationIds);
    final eventData = _CameraAnimationEventData(
      flutterMapLibreAnimation: run.id,
    );
    _nextGestureCausedByController = true;
    // The animation ends synchronously when it jumps, for example if the
    // browser prefers reduced motion, so [run] is set before it starts.
    switch (animation) {
      case CameraAnimationEase():
        _map.easeTo(target as interop.EaseToOptions, eventData);
      case CameraAnimationFly():
        _map.flyTo(target as interop.FlyToOptions, eventData);
    }
    return run.result;
  }

  @override
  Future<void> stopCamera() async {
    if (_animation == null) return;
    _endAnimation(CameraAnimationResult.cancelled);
    _map.stop();
  }

  @override
  Future<CameraPosition> cameraFor(CameraUpdate update) async {
    final current = getCamera();
    final target = _target(update, resetPadding: false);
    if (target == null) return current;
    T? field<T extends JSAny>(String name) =>
        target.has(name) ? target[name] as T? : null;
    final padding = field<interop.PaddingOptions>('padding');
    return CameraPosition(
      center: field<interop.LngLat>('center')?.toGeographic() ?? current.center,
      zoom: field<JSNumber>('zoom')?.toDartDouble ?? current.zoom,
      bearing: field<JSNumber>('bearing')?.toDartDouble ?? current.bearing,
      pitch: field<JSNumber>('pitch')?.toDartDouble ?? current.pitch,
      roll: field<JSNumber>('roll')?.toDartDouble ?? current.roll,
      padding: padding?.toEdgeInsets() ?? current.padding,
    );
  }

  /// The [_target] of [update], which ends the running animation with
  /// [result]. If there is no target, the animation keeps running, unless
  /// working out the target stopped it.
  JSObject? _targetReplacing(
    CameraUpdate update,
    CameraAnimationResult result,
  ) {
    final previous = _animation;
    // Moves that stop the running animation don't complete it as reaching
    // its target.
    _animation = null;
    _targetStoppedCamera = false;
    final target = _target(update);
    if (target == null && !_targetStoppedCamera) {
      _animation = previous;
    } else {
      // Nothing takes over when the padding reset stopped the camera but
      // there is no target, so the running animation was cancelled.
      previous?.end(target == null ? CameraAnimationResult.cancelled : result);
    }
    return target;
  }

  /// Whether the last [_target] reset the padding, which stops the camera.
  var _targetStoppedCamera = false;

  /// The gl-js camera options that move the map to [update], with only the
  /// fields that change, or null if a fit target doesn't fit the map.
  ///
  /// With [resetPadding], the padding of earlier camera moves is reset
  /// before a target is fitted, which stops a running animation.
  JSObject? _target(CameraUpdate update, {bool resetPadding = true}) {
    final options = JSObject();
    switch (update) {
      case CameraUpdatePosition(:final center, :final padding, :final anchor):
        if (center != null) options['center'] = center.toJs();
        if (update.zoom case final zoom?) options['zoom'] = zoom.toJS;
        if (update.bearing case final bearing?) {
          options['bearing'] = bearing.toJS;
        }
        if (update.pitch case final pitch?) options['pitch'] = pitch.toJS;
        if (update.roll case final roll?) options['roll'] = roll.toJS;
        if (padding != null) options['padding'] = padding.toJs();
        if (anchor != null) {
          options['around'] = _map.unproject(anchor.toJs());
        }
      case CameraUpdateFit():
        final padding = update.padding.toJs();
        if (resetPadding) {
          // MapLibre GL JS fits bounds into the padding of earlier camera
          // moves as well, so that padding is reset first.
          final container = _map.getContainer();
          if (!_cameraPaddingReset.runBeforeFitBounds(
            camera: _map,
            viewportWidth: container.clientWidth,
            viewportHeight: container.clientHeight,
            fitPadding: padding,
          )) {
            return null;
          }
          _targetStoppedCamera = true;
        }
        final pitch = update.pitch ?? _map.getPitch();
        final camera = _map.cameraForBounds(
          update.bounds.toJs(),
          interop.FitBoundsOptions(
            padding: padding,
            bearing: update.bearing ?? _map.getBearing(),
            pitch: pitch,
            // An explicit null would reach gl-js as a max zoom of 0.
            maxZoom: update.maxZoom ?? double.maxFinite,
          ),
        );
        if (camera == null) return null;
        options['center'] = camera.center;
        options['zoom'] = camera.zoom.toJS;
        options['bearing'] = camera.bearing.toJS;
        options['pitch'] = (camera.pitch ?? pitch).toJS;
    }
    return options;
  }

  /// Ends the running [animateCamera] with [result].
  void _endAnimation(CameraAnimationResult result) {
    final animation = _animation;
    _animation = null;
    animation?.end(result);
  }

  @override
  CameraPosition getCamera() => CameraPosition(
    center: _map.getCenter().toGeographic(),
    zoom: _map.getZoom().toDouble(),
    pitch: _map.getPitch().toDouble(),
    bearing: _map.getBearing().toDouble(),
    roll: _map.getRoll().toDouble(),
    padding: _map.getPadding().toEdgeInsets(),
  );

  /// https://wiki.openstreetmap.org/wiki/Zoom_levels
  @override
  double getMetersPerPixelAtLatitude(double latitude) =>
      earthCircumferenceWgs84 *
      cos(latitude * degree2Radian) /
      pow(2, _map.getZoom() + 9);

  @override
  GeoBox getVisibleBounds() {
    final bounds = _map.getBounds();
    return GeoBox(
      west: bounds.getWest().toDouble(),
      south: bounds.getSouth().toDouble(),
      east: bounds.getEast().toDouble(),
      north: bounds.getNorth().toDouble(),
    );
  }

  @override
  Future<List<RenderedFeature>> queryRenderedFeatures(
    QueryGeometry geometry, {
    List<String>? layerIds,
    Expression<bool>? filter,
  }) async {
    if (!mounted) return const [];
    // Only set fields go into the options, since gl-js reads an explicit
    // null as a value.
    final options = JSObject();
    if (layerIds != null) {
      options['layers'] = layerIds.map((l) => l.toJS).toList().toJS;
    }
    if (filter != null) options['filter'] = filter.toJson().jsify();
    final features = switch (geometry) {
      QueryGeometryPoint(:final point) => _map.queryRenderedFeatures(
        point.toJs(),
        options,
      ),
      QueryGeometryRect(:final rect) => _map.queryRenderedFeaturesRect(
        [rect.bottomLeft.toJs(), rect.topRight.toJs()].toJS,
        options,
      ),
      QueryGeometryViewport() => _map.queryRenderedFeaturesAll(options),
    };
    return [for (final f in features.toDart) f.toRenderedFeature()];
  }

  @override
  Future<List<SourceFeature>> querySourceFeatures(
    String sourceId, {
    String? sourceLayer,
    Expression<bool>? filter,
  }) async {
    // gl-js throws for a source that the style doesn't have.
    if (!mounted || _map.getSource(sourceId) == null) return const [];
    final options = JSObject();
    if (sourceLayer != null) options['sourceLayer'] = sourceLayer.toJS;
    if (filter != null) options['filter'] = filter.toJson().jsify();
    return _map
        .querySourceFeatures(sourceId, options)
        .toDart
        // gl-js leaves the source layer of source features unset, and all of
        // them come from the queried one.
        .map(
          (f) => f.toSourceFeature(sourceLayer: f.sourceLayer ?? sourceLayer),
        )
        .toList(growable: false);
  }

  @override
  Future<double> getClusterExpansionZoom(String sourceId, int clusterId) async {
    final source = _clusterSource(sourceId);
    if (source == null) {
      throw StateError('The map has no GeoJSON source "$sourceId".');
    }
    return (await source.getClusterExpansionZoom(clusterId).toDart)
        .toDartDouble;
  }

  @override
  Future<List<SourceFeature>> getClusterChildren(
    String sourceId,
    int clusterId,
  ) async {
    final source = _clusterSource(sourceId);
    if (source == null) return const [];
    return [
      for (final f
          in (await source.getClusterChildren(clusterId).toDart).toDart)
        f.toSourceFeature(),
    ];
  }

  @override
  Future<List<SourceFeature>> getClusterLeaves(
    String sourceId,
    int clusterId, {
    int limit = 10,
    int offset = 0,
  }) async {
    final source = _clusterSource(sourceId);
    if (source == null) return const [];
    final leaves = await source
        .getClusterLeaves(clusterId, limit, offset)
        .toDart;
    return [for (final f in leaves.toDart) f.toSourceFeature()];
  }

  /// gl-js logs no internal state.
  @override
  Future<void> dumpDebugLogs() async {}

  /// The GeoJSON source [sourceId], or null if the map is gone or has none.
  interop.SourceSpecification? _clusterSource(String sourceId) {
    if (!mounted) return null;
    final source = _map.getSource(sourceId);
    if (source == null || source.type != 'geojson') return null;
    return source;
  }

  /// Moves the camera of the new map to [initCamera] before its first frame.
  void _applyInitialCamera(CameraUpdate initCamera) {
    final target = _target(initCamera, resetPadding: false);
    if (target != null) _map.jumpTo(target as interop.JumpToOptions);
  }

  JSAny _jsStyle(MapStyle style) => switch (style) {
    MapStyleJson(:final json) =>
      (jsonDecode(json) as Map<String, dynamic>).jsify() ??
          (throw StateError('Failed to convert style JSON to JS object.')),
    MapStyleUrl(:final url) => url.toJS,
    MapStyleAsset(:final asset) => AssetManager().getAssetUrl(asset).toJS,
    MapStyleFile() => throw UnsupportedError(
      'MapStyle.file is not supported on web, use MapStyle.url or '
      'MapStyle.asset.',
    ),
  };

  /// Loads [style], see [MapOptions.style].
  void _setStyle(MapStyle style) {
    // The map's style commands reach the new style from here on.
    this.style?.markReplaced();
    if (_styleReady.isCompleted) _styleReady = Completer();
    // The layers of MapLibreMap.layers go with the old style.
    detachAnnotations();
    // The style.load listener of initState calls _onStyleLoaded.
    _map.setStyle(_jsStyle(style));
    _onLoadingStarted();
  }

  /// Whether a style loads, until the next idle event, see
  /// [MapLibreMap.onLoadingFinished].
  var _loading = false;

  void _onLoadingStarted() {
    _loading = true;
    effectiveWidget.onLoadingStarted?.call(const MapEventLoadingStarted());
  }

  /// Why the camera moves, from the start of the move on.
  CameraChangeReason _moveReason = CameraChangeReason.map;

  void _onCameraMoveEnd() {
    final event = MapEventCameraMoveEnd(
      camera: getCamera(),
      reason: _moveReason,
    );
    _report(() => effectiveWidget.onCameraMoveEnd?.call(event));
  }

  /// Whether [applyCamera] moves the camera while the widget builds.
  var _applyingCamera = false;

  /// Whether a redraw of [applyCamera] waits for the end of the frame.
  var _redrawScheduled = false;

  /// Calls the camera callback [call] right away, or after the build while
  /// [applyCamera] moves the camera, as callbacks may rebuild other widgets.
  void _report(void Function() call) =>
      _applyingCamera ? scheduleMicrotask(call) : call();

  /// The listener of the render event, which fires for every frame, so it
  /// is only registered while [MapLibreMap.onRenderFrame] is set.
  JSExportedDartFunction? _renderListener;

  /// Whether the map is reporting a frame it just drew, during which
  /// [takeSnapshot] reads the canvas of that frame.
  var _reportingFrame = false;

  void _updateRenderListener() {
    final listens = effectiveWidget.onRenderFrame != null;
    if (listens == (_renderListener != null)) return;
    if (listens) {
      final listener = (interop.MapLibreEvent event) {
        _reportingFrame = true;
        try {
          effectiveWidget.onRenderFrame?.call(const MapEventRenderFrame());
        } finally {
          _reportingFrame = false;
        }
      }.toJS;
      _renderListener = listener;
      _map.on(interop.MapEventType.render, listener);
    } else {
      _map.off(interop.MapEventType.render, _renderListener!);
      _renderListener = null;
    }
  }

  void _onStyleLoaded() {
    final previous = style?..dispose();
    final styleCtrl = StyleControllerWeb(_map, _placementFadeDuration)
      ..load()
      ..applyGlobalState(options.globalState, previous: previous);
    style = styleCtrl;
    if (!_styleReady.isCompleted) _styleReady.complete(styleCtrl);
    effectiveWidget.onStyleLoaded?.call(styleCtrl);
    attachAnnotations(styleCtrl);
    // setState is needed to refresh the flutter widgets used in MapLibreMap.children.
    setState(() {});
  }
}

/// Applies gestures with MapLibre GL JS camera methods. Its own handlers are
/// off, as Flutter recognizes the gestures.
class _WebGestureCamera implements GestureCameraSink {
  _WebGestureCamera(this._state);

  final MapLibreMapStateWeb _state;

  interop.JsMap get _map => _state._map;

  @override
  void gestureStart() {
    if (!_state._mapCreated) return;
    _state._endAnimation(CameraAnimationResult.cancelled);
    // Catches a fling, whose end then reports the end of its move.
    _map.stop();
    _state
      .._gestureMoving = true
      .._gestureMoveStarted = false;
  }

  @override
  void gestureUpdate(GestureCameraUpdate update) {
    if (!_state._mapCreated) return;
    if (update.pans) {
      // Puts the location under the pointer where the pointer is now, which
      // keeps it under the pointer in every projection.
      _putLocationAt(_map.unproject(update.panFrom!.toJs()), update.panTo!);
    }
    if (update.zoomBy == 0 && update.rotateBy == 0 && update.pitchBy == 0) {
      return;
    }
    final around = update.around;
    if (around == null) {
      _map.jumpTo(
        interop.JumpToOptions(
          zoom: _map.getZoom() + update.zoomBy,
          bearing: _map.getBearing() + update.rotateBy,
          pitch: _map.getPitch() + update.pitchBy,
        ),
      );
      return;
    }
    _map.jumpTo(
      _cameraAround(
        around,
        zoomBy: update.zoomBy,
        rotateBy: update.rotateBy,
        pitchBy: update.pitchBy,
      ).options,
    );
  }

  /// The camera after zooming, rotating and tilting by the given amounts
  /// while the location at [around] stays there.
  ///
  /// GL JS's `around` drifts by hundreds of pixels on the globe. Changing the
  /// camera first and then putting the location back with the pan step stays
  /// exact in every projection. Those writes only work out the target and
  /// are undone, so a step is one camera write and can be animated.
  _WebCamera _cameraAround(
    Offset around, {
    double zoomBy = 0,
    double rotateBy = 0,
    double pitchBy = 0,
  }) {
    final location = _map.unproject(around.toJs());
    final before = _camera();
    _state._silentCamera = true;
    try {
      _map.jumpTo(
        interop.JumpToOptions(
          zoom: before.zoom + zoomBy,
          bearing: before.bearing + rotateBy,
          pitch: before.pitch + pitchBy,
        ),
      );
      _putLocationAt(location, around);
      return _camera();
    } finally {
      _map.jumpTo(before.options);
      _state._silentCamera = false;
    }
  }

  /// Moves the camera so that [location] is drawn at [point], with the
  /// camera kept within its bounds.
  ///
  /// GL JS's `easeTo` with a `center` and an `offset` keeps that location,
  /// not the camera center, within the bounds, so a location near the edge
  /// of the view jumps by up to half a view near `maxBounds`. A map drawn in
  /// Mercator works out the center first and constrains that. A map drawn
  /// as a globe ignores `maxBounds` and keeps `easeTo`.
  void _putLocationAt(interop.LngLat location, Offset point) {
    if (!_drawsGlobe) {
      final center = mercatorPanCenter(
        center: _map.getCenter().toGeographic(),
        from: location.toGeographic(),
        to: _map.unproject(point.toJs()).toGeographic(),
      );
      _map.jumpTo(interop.JumpToOptions(center: center.toJs()));
      return;
    }
    _map.easeTo(
      interop.EaseToOptions(
        center: location,
        offset: (point - _mapCenter).toJs(),
        duration: 0,
      ),
    );
  }

  /// Whether GL JS draws the map as a globe now. A globe style that is
  /// zoomed in is drawn in Mercator. GL JS has no public getter for this:
  /// `style.projection.transitionState` is internal, and is above 0 only
  /// while the map is drawn as a globe.
  bool get _drawsGlobe {
    final projection = _map.styleObject?.getProperty<JSObject?>(
      'projection'.toJS,
    );
    final state = projection?.getProperty<JSNumber?>('transitionState'.toJS);
    return state != null && state.toDartDouble > 0;
  }

  _WebCamera _camera() => (
    center: _map.getCenter(),
    zoom: _map.getZoom(),
    bearing: _map.getBearing(),
    pitch: _map.getPitch(),
  );

  @override
  void gestureEnd({GestureVelocity velocity = GestureVelocity.zero}) {
    if (!_state._gestureMoving) return;
    _state._gestureMoving = false;
    if (!_state._gestureMoveStarted) return;
    if (!_fling(velocity)) {
      _state._onCameraMoveEnd();
    }
  }

  /// Pans, zooms and rotates on after a release at [velocity] as GL JS does,
  /// slowing down. The fling's end reports the end of the move.
  bool _fling(GestureVelocity velocity) {
    final pan = _panInertia.glide(velocity.pan.distance);
    final zoom = _zoomInertia.glide(velocity.zoom.abs());
    final rotate = _bearingInertia.glide(velocity.rotate.abs());
    final seconds = max(pan.seconds, max(zoom.seconds, rotate.seconds));
    if (seconds == 0) return false;
    final target = zoom.amount == 0 && rotate.amount == 0
        ? _camera()
        : _cameraAround(
            velocity.around ?? _mapCenter,
            zoomBy: zoom.amount * velocity.zoom.sign,
            rotateBy: (rotate.amount * velocity.rotate.sign).clamp(-179, 179),
          );
    // The move already started with the gesture.
    _state
      .._gestureMoving = true
      .._gestureMoveStarted = true;
    _map.easeTo(
      interop.EaseToOptions(
        center: target.center,
        zoom: target.zoom,
        bearing: target.bearing,
        offset: pan.amount == 0
            ? null
            : (velocity.pan / velocity.pan.distance * pan.amount).toJs(),
        duration: seconds * 1000,
        easing: _flingCurve.transform.toJS,
        essential: true,
      ),
    );
    _state._gestureMoving = false;
    return true;
  }

  @override
  void zoomBy(
    double levels,
    Offset around, {
    Duration duration = Duration.zero,
  }) {
    if (!_state._mapCreated) return;
    // Ends a running animation before working out the target, so that its
    // end is reported.
    _state._endAnimation(CameraAnimationResult.cancelled);
    _map.stop();
    final target = _cameraAround(around, zoomBy: levels);
    _state._nextMoveByUser = true;
    _map.easeTo(
      interop.EaseToOptions(
        center: target.center,
        zoom: target.zoom,
        duration: duration.inMilliseconds,
        essential: true,
      ),
    );
  }

  Offset get _mapCenter {
    final canvas = _map.getCanvas();
    return Offset(canvas.clientWidth / 2, canvas.clientHeight / 2);
  }
}

typedef _WebCamera = ({
  interop.LngLat center,
  num zoom,
  num bearing,
  num pitch,
});

extension on _WebCamera {
  interop.JumpToOptions get options => interop.JumpToOptions(
    center: center,
    zoom: zoom,
    bearing: bearing,
    pitch: pitch,
  );
}

/// How one part of a fling slows down, as in GL JS: the release speed counts
/// `_flingLinearity` times, up to `maxSpeed`, and slows by `deceleration` per
/// second.
typedef _Inertia = ({double maxSpeed, double deceleration});

extension on _Inertia {
  /// How far a part released at [speed] moves on, and for how long.
  ({double amount, double seconds}) glide(double speed) {
    if (!speed.isFinite || speed <= 0) return (amount: 0, seconds: 0);
    final start = min(speed * _flingLinearity, maxSpeed);
    final seconds = start / (deceleration * _flingLinearity);
    return (amount: start * seconds / 2, seconds: seconds);
  }
}

// The inertia of MapLibre GL JS, in logical pixels, zoom levels and degrees.
const _flingLinearity = 0.3;
const _Inertia _panInertia = (maxSpeed: 1400, deceleration: 2500);
const _Inertia _zoomInertia = (maxSpeed: 40, deceleration: 20);
const _Inertia _bearingInertia = (maxSpeed: 360, deceleration: 1000);
const _flingCurve = Cubic(0, 0, 0.3, 1);

/// A running [MapLibreMapStateWeb.animateCamera], whose moves carry [id] in
/// their event data.
class _WebCameraAnimation {
  _WebCameraAnimation(this.id);

  final int id;
  final _result = Completer<CameraAnimationResult>();

  Future<CameraAnimationResult> get result => _result.future;

  void end(CameraAnimationResult result) {
    if (!_result.isCompleted) _result.complete(result);
  }
}

/// The event data that tags the moves of an animation.
@anonymous
@JS()
extension type _CameraAnimationEventData._(JSObject _) implements JSObject {
  external factory _CameraAnimationEventData({
    required int flutterMapLibreAnimation,
  });

  external int? get flutterMapLibreAnimation;
}
