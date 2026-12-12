import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../core/utils/world_wrap.dart';
import '../../services/boundary_service.dart';
import '../../services/debug/map_drag_trace.dart';
import '../../services/debug/runtime_rendering_probe.dart';
import '../../services/vector_basemap_pmtiles.dart';
import '../../services/vector_basemap_service.dart';
import 'vector_basemap_gpu_overlays.dart';

enum VectorBasemapBackend { mapLibreGpu, cpuCanvas }

// Android's first-frame wake is part of the normal native gesture path.

bool get _wakeFirstAndroidGestureFrame =>
    !kIsWeb &&
    defaultTargetPlatform == TargetPlatform.android;

/// Associates a changed requested gesture camera with a later camera from a
/// texture MapLibre finished handing to Flutter. This does not measure display
/// presentation: use the separate SurfaceFlinger actual-present timestamps.
@visibleForTesting
class NativeGestureFirstFrameProbe {
  static const _capacity = 12;
  final _requests = List<ml.CameraPosition?>.filled(_capacity, null);
  ml.CameraPosition? _anchor;
  int _requestCount = 0;
  bool _matched = false;

  void begin(ml.CameraPosition? lastShown) {
    end();
    if (lastShown != null && _valid(lastShown)) _anchor = lastShown;
  }

  void end() {
    _anchor = null;
    _requestCount = 0;
    _matched = false;
  }

  /// True once per gesture, and only for the first real coordinate request.
  bool request(ml.CameraPosition camera) {
    final anchor = _anchor;
    if (anchor == null ||
        !_valid(camera) ||
        _sameCamera(anchor, camera) ||
        _matched) {
      return false;
    }
    _requests[_requestCount % _capacity] = camera;
    _requestCount++;
    return _requestCount == 1;
  }

  /// A stale rerender, world-copy alias, or a camera never requested by
  /// this gesture cannot become the first changed-camera witness.
  bool observeShown(ml.CameraPosition camera) {
    final anchor = _anchor;
    if (anchor == null ||
        _matched ||
        !_valid(camera) ||
        _sameCamera(anchor, camera)) {
      return false;
    }
    final count = math.min(_requestCount, _capacity);
    for (var i = 0; i < count; i++) {
      final requested = _requests[i];
      if (requested != null && _sameCamera(requested, camera)) {
        _matched = true;
        return true;
      }
    }
    return false;
  }

  static bool _valid(ml.CameraPosition c) =>
      c.center.lat.isFinite &&
      c.center.lon.isFinite &&
      c.zoom.isFinite &&
      c.bearing.isFinite;

  static bool _sameCamera(ml.CameraPosition a, ml.CameraPosition b) {
    const epsilon = 1e-9;
    final longitude = WorldWrap.longitudeClosestTo(b.center.lon, a.center.lon);
    final bearingDelta = ((a.bearing - b.bearing + 180) % 360) - 180;
    return (a.center.lat - b.center.lat).abs() <= epsilon &&
        (a.center.lon - longitude).abs() <= epsilon &&
        (a.zoom - b.zoom).abs() <= epsilon &&
        bearingDelta.abs() <= epsilon;
  }
}

bool _isFlutterTestBinding() {
  final bindingName = WidgetsBinding.instance.runtimeType.toString();
  return bindingName.contains('TestWidgetsFlutterBinding') ||
      bindingName.contains('AutomatedTestWidgetsFlutterBinding');
}

/// Coordinates scoped observation of MapLibre initialization errors reported via
/// [FlutterError.reportError] without clobbering existing error handlers.
class _MapLibreInitErrorHub {
  static final Set<void Function(FlutterErrorDetails)> _listeners = {};
  static FlutterExceptionHandler? _originalHandler;
  static bool _installed = false;

  static void add(void Function(FlutterErrorDetails) listener) {
    _listeners.add(listener);
    if (!_installed) {
      _originalHandler = FlutterError.onError;
      FlutterError.onError = _handle;
      _installed = true;
    }
  }

  static void remove(void Function(FlutterErrorDetails) listener) {
    _listeners.remove(listener);
    if (_listeners.isEmpty && _installed) {
      if (identical(FlutterError.onError, _handle)) {
        FlutterError.onError = _originalHandler;
      }
      _originalHandler = null;
      _installed = false;
    }
  }

  static void _handle(FlutterErrorDetails details) {
    final library = details.library;
    if (library == 'maplibre_native' || library == 'maplibre_web') {
      for (final listener in List.of(_listeners)) {
        listener(details);
      }
    }
    _originalHandler?.call(details);
  }
}

class VectorBasemapLayer extends StatefulWidget {
  const VectorBasemapLayer({
    super.key,
    this.service,
    this.retainGraphics = true,
    this.preferCpuCanvas = false,
    this.overlayChild,
    this.externalPointerGestures,
    this.directNativeHost = false,
    this.onDirectGpuUnavailable,
    this.allowGpuWeatherRasters = true,
    this.allowGpuIntensityFills = true,
    this.allowGpuFaults = true,
    this.allowGpuStationDots = true,
  });

  final VectorBasemapService? service;
  final bool retainGraphics;

  /// Explicitly selects the no-GPU Flutter Canvas renderer (used for static
  /// poster PNG export in [EventRenderPage] and explicit CPU compatibility).
  final bool preferCpuCanvas;

  /// Optional map overlay subtree (labels, stations, fills, waves, markers).
  ///
  /// When GPU MapLibre rendering is active, [overlayChild] is mounted inside
  /// `MapLibreMap.children` under a frame-locked [MapInheritedModel] driven by
  /// MapLibre's presented camera instead of the requested gesture camera.
  final Widget? overlayChild;
  final ValueNotifier<bool>? externalPointerGestures;

  /// The surrounding host has no FlutterMap gesture or rendering widget.
  final bool directNativeHost;

  /// An unrecoverable GPU failure switches the entire parent host to CPU.
  final VoidCallback? onDirectGpuUnavailable;

  /// Whether Z-order permits rendering supported regional weather radar/cloud
  /// image overlays natively inside MapLibre GPU raster layers.
  final bool allowGpuWeatherRasters;

  /// Whether Z-order permits rendering intensity fills natively inside MapLibre
  /// GPU style layers (disabled when a Flutter raster layer such as JMA/NSMC
  /// radar/cloud or typhoon sits below intensity fills).
  final bool allowGpuIntensityFills;

  /// Whether Z-order permits rendering active fault lines natively inside
  /// MapLibre GPU line layers.
  final bool allowGpuFaults;

  /// Whether Z-order permits rendering station dots natively inside MapLibre
  /// GPU circle layers.
  final bool allowGpuStationDots;

  static const oceanColor = Color(0xFF202124);
  static const landColor = Color(0xFF393939);
  static const borderColor = Color(0xFFBBBBBB);

  /// Compile-time override (`--dart-define=RQ_VECTOR_BASEMAP_CPU=true`) to
  /// force the no-GPU CPU Canvas renderer on GPU-less environments.
  static const bool forceCpuCanvasFromEnv = bool.fromEnvironment(
    'RQ_VECTOR_BASEMAP_CPU',
  );

  static bool _gpuFallbackActive = false;
  static String? _lastGpuFallbackReason;

  /// Whether this session fell back to the no-GPU CPU Canvas renderer after
  /// detecting that MapLibre GPU rendering is unavailable.
  static bool get gpuFallbackActive => _gpuFallbackActive;
  static String? get lastGpuFallbackReason => _lastGpuFallbackReason;

  @visibleForTesting
  static void resetGpuFallbackForTest() {
    _gpuFallbackActive = false;
    _lastGpuFallbackReason = null;
  }

  @visibleForTesting
  static void markGpuUnavailableForTest(String reason) {
    _gpuFallbackActive = true;
    _lastGpuFallbackReason = reason;
  }

  static bool shouldUseCpuCanvas({
    required bool preferCpuCanvas,
    required bool hasInjectedService,
  }) {
    if (preferCpuCanvas ||
        forceCpuCanvasFromEnv ||
        hasInjectedService ||
        _gpuFallbackActive ||
        _isFlutterTestBinding()) {
      return true;
    }
    return !isMapLibreVectorBasemapSupported();
  }

  @override
  State<VectorBasemapLayer> createState() => _VectorBasemapLayerState();
}

class _VectorBasemapLayerState extends State<VectorBasemapLayer> {
  // CPU Canvas fallback state (preserved intact for no-GPU & static export).
  Widget? _drawing;
  List<Widget>? _layers;
  List<List<Polygon<Object>>>? _polygons;
  List<List<Polyline<Object>>>? _polylines;
  LatLngBounds? _projectionWindow;
  int? _windowZoom;
  bool _cpuFailed = false;
  bool _cpuLoading = false;

  // MapLibre GPU state.
  ml.MapStyle? _mapStyle;
  bool _mapLibreLoading = false;
  bool _mapLibreCreated = false;
  bool _mapLibreRenderedFrame = false;
  ml.MapController? _nativeMap;
  MapControllerImpl? _interactionController;
  ml.CameraPosition? _lastRequestedCamera;
  bool _mirroringGesture = false;
  double? _nativeGestureLongitude;
  late final _firstGestureFrame = NativeGestureFirstFrameProbe();
  ml.CameraPosition? _lastNativeShownCamera;

  bool get _firstGestureProbeEnabled =>
      MapDragTrace.enabled || _wakeFirstAndroidGestureFrame;

  void _observeNativeShownCamera(ml.CameraPosition camera) {
    _lastNativeShownCamera = camera;
    if (!MapDragTrace.enabled || !_firstGestureFrame.observeShown(camera))
      return;
    MapDragTrace.mark('RQ/camera.firstGestureNativeFrame');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) MapDragTrace.mark('RQ/camera.firstGestureFlutterFrameBuilt');
    });
  }

  void _requestFirstGestureWake(ml.CameraPosition camera) {
    if (!_firstGestureProbeEnabled ||
        !_firstGestureFrame.request(camera) ||
        !_wakeFirstAndroidGestureFrame)
      return;
    final binding = WidgetsBinding.instance;
    if (binding.hasScheduledFrame) return;
    // One ordinary Flutter frame request at the accepted native camera
    // change. It cannot mark an old texture with the requested camera, alter
    // the native render queue, or drive any future idle/drag frames.
    binding.ensureVisualUpdate();
    if (binding.hasScheduledFrame)
      MapDragTrace.mark('RQ/camera.firstGestureWake');
  }

  bool _cameraMovePending = false;
  ml.CameraPosition? _initialNativeCamera;
  int _gestureNotification = 0;
  VectorBasemapGpuOverlayController? _gpuOverlayController;
  final GlobalKey _overlaySlotKey = GlobalKey(
    debugLabel: 'vectorBasemapOverlaySlot',
  );
  Timer? _initWatchdog;
  Timer? _contextLostTimer;
  bool _directFallbackPending = false;
  void Function(FlutterErrorDetails)? _initErrorListener;

  // Chosen once for this map instance. Changing widget inputs or another
  // instance's startup failure cannot silently replace this map's renderer.
  late VectorBasemapBackend _backend;
  VectorBasemapBackend get activeBackend => _backend;

  @override
  void initState() {
    super.initState();
    _backend =
        VectorBasemapLayer.shouldUseCpuCanvas(
          preferCpuCanvas: widget.preferCpuCanvas,
          hasInjectedService: widget.service != null,
        )
        ? VectorBasemapBackend.cpuCanvas
        : VectorBasemapBackend.mapLibreGpu;
    _ensureActiveBackendLoaded();
  }

  @override
  void didUpdateWidget(VectorBasemapLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.retainGraphics && !widget.retainGraphics) {
      _releaseNativeCamera();
      _drawing = null;
      _layers = null;
      _projectionWindow = null;
      _windowZoom = null;
      _cancelMapLibreInitGuards();
      _disposeGpuOverlayController();
      _mapLibreCreated = false;
      _mapLibreRenderedFrame = false;
    } else if (!oldWidget.retainGraphics && widget.retainGraphics) {
      _ensureActiveBackendLoaded();
    }
    // Explicit preference changes are applied by constructing a new map
    // instance; a live backend never switches in response to a rebuild.
  }

  @override
  void dispose() {
    _releaseNativeCamera();
    _cancelMapLibreInitGuards();
    _disposeGpuOverlayController();
    super.dispose();
  }

  void _disposeGpuOverlayController() {
    if (RuntimeRenderingProbe.mapBisectEnabled) {
      RuntimeRenderingProbe.unbindBisectStyle(_gpuOverlayController?.style);
    }
    _gpuOverlayController?.markDisposed();
    _gpuOverlayController = null;
  }

  void _ensureActiveBackendLoaded() {
    if (!widget.retainGraphics) return;
    if (activeBackend == VectorBasemapBackend.cpuCanvas) {
      _loadCpuCanvas();
    } else {
      _loadMapLibreStyle();
    }
  }

  void _cancelMapLibreInitGuards() {
    _initWatchdog?.cancel();
    _initWatchdog = null;
    _contextLostTimer?.cancel();
    _contextLostTimer = null;
    final listener = _initErrorListener;
    if (listener != null) {
      _MapLibreInitErrorHub.remove(listener);
      _initErrorListener = null;
    }
  }

  void _fallbackToCpuCanvas(String reason) {
    if (!mounted || _directFallbackPending ||
        activeBackend == VectorBasemapBackend.cpuCanvas) return;
    _cancelMapLibreInitGuards();
    _releaseNativeCamera();
    _disposeGpuOverlayController();
    VectorBasemapLayer._gpuFallbackActive = true;
    VectorBasemapLayer._lastGpuFallbackReason = reason;
    debugPrint(
      'VectorBasemapLayer: MapLibre GPU unavailable ($reason); '
      'switching to CPU Canvas compatibility renderer.',
    );
    if (!mounted) return;
    final fallback = widget.onDirectGpuUnavailable;
    if (widget.directNativeHost && fallback != null) {
      _directFallbackPending = true;
      // Do not paint a CPU layer inside a GPU host, even for one frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) fallback();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }
    setState(() {
      _backend = VectorBasemapBackend.cpuCanvas;
      _mapStyle = null;
      _mapLibreLoading = false;
      _mapLibreCreated = false;
      _mapLibreRenderedFrame = false;
    });
    _loadCpuCanvas();
  }

  Future<void> _loadMapLibreStyle() async {
    if (_directFallbackPending || _mapStyle != null || _mapLibreLoading) return;
    _mapLibreLoading = true;
    _armMapLibreInitGuards();
    try {
      final pmtilesUrl = await resolveVectorBasemapPmTilesUrl();
      if (!mounted) return;
      if (activeBackend != VectorBasemapBackend.mapLibreGpu) return;
      final styleJson = buildVectorBasemapStyleJson(pmtilesUrl);
      setState(() {
        _mapStyle = ml.MapStyle.json(styleJson);
        _mapLibreLoading = false;
      });
    } catch (error) {
      _mapLibreLoading = false;
      _fallbackToCpuCanvas('PMTiles asset setup failed: $error');
    }
  }

  void _armMapLibreInitGuards() {
    if (_directFallbackPending || _mapLibreRenderedFrame) return;
    if (_initErrorListener == null) {
      void listener(FlutterErrorDetails details) {
        if (!_mapLibreRenderedFrame) {
          _fallbackToCpuCanvas(
            '${details.library ?? 'maplibre'} init error: ${details.exceptionAsString()}',
          );
        }
      }

      _initErrorListener = listener;
      _MapLibreInitErrorHub.add(listener);
    }
    _initWatchdog ??= Timer(const Duration(seconds: 8), () {
      if (!mounted || _mapLibreRenderedFrame) return;
      _fallbackToCpuCanvas(
        _mapLibreCreated
            ? 'MapLibre did not render a frame within 8s'
            : 'MapLibre GPU context did not initialize within 8s',
      );
    });
  }

  Future<void> _loadCpuCanvas() async {
    if (_polygons != null || _cpuLoading) return;
    _cpuLoading = true;
    try {
      final data = await (widget.service ?? VectorBasemapService.instance)
          .load();
      if (!mounted) return;
      final polygons = <List<Polygon<Object>>>[];
      final polylines = <List<Polyline<Object>>>[];
      for (final dataset in data) {
        polygons.add(
          List.unmodifiable(
            dataset.polygons.map(
              (p) => Polygon<Object>(
                points: p.rings.first,
                holePointsList: p.rings.length > 1 ? p.rings.sublist(1) : null,
                color: VectorBasemapLayer.landColor,
                borderStrokeWidth: 0,
              ),
            ),
          ),
        );
        polylines.add(
          List.unmodifiable(
            dataset.borders.map(
              (points) => Polyline<Object>(
                points: points,
                color: VectorBasemapLayer.borderColor,
                strokeWidth: 1,
              ),
            ),
          ),
        );
      }
      setState(() {
        _polygons = polygons;
        _polylines = polylines;
        _cpuLoading = false;
        _cpuFailed = false;
      });
    } catch (error) {
      _cpuLoading = false;
      debugPrint('Vector basemap load failed: ${error.runtimeType}');
      if (mounted) setState(() => _cpuFailed = true);
    }
  }

  void _prepareWindow(MapCamera camera) {
    final bounds = camera.visibleBounds;
    final zoom = camera.zoom.floor();
    if (_windowZoom == zoom &&
        _projectionWindow?.containsBounds(bounds) == true) {
      return;
    }
    // Buffer the viewport so ordinary small pans reuse projected geometry.
    // The margin also includes flutter_map's ten-pixel polyline culling area.
    final strokeMargin = 10 / math.pow(2, camera.zoom);
    final latMargin = math.max(
      (bounds.north - bounds.south) * .35,
      strokeMargin,
    );
    final lngMargin = math.max(bounds.longitudeWidth * .35, strokeMargin);
    final window = LatLngBounds.unsafe(
      north: math.min(90, bounds.north + latMargin),
      south: math.max(-90, bounds.south - latMargin),
      east: math.min(180, bounds.east + lngMargin),
      west: math.max(-180, bounds.west - lngMargin),
    );
    bool nearViewport(LatLngBounds geometry) {
      if (geometry.south > window.north || geometry.north < window.south) {
        return false;
      }
      // At a world edge, retain all longitudes: a path can wrap into view.
      // This conservative selection matches the renderer's world-edge culling.
      return window.east == 180 ||
          window.west == -180 ||
          geometry.isOverlapping(window);
    }

    _layers = [
      for (var i = 0; i < _polygons!.length; i++) ...[
        PolygonLayer<Object>(
          polygons: List.unmodifiable(
            _polygons![i].where((p) => nearViewport(p.boundingBox)),
          ),
          polygonCulling: true,
          drawInSingleWorld: true,
          polygonLabels: false,
          simplificationTolerance: 0.5,
        ),
        PolylineLayer<Object>(
          polylines: List.unmodifiable(
            _polylines![i].where((p) => nearViewport(p.boundingBox)),
          ),
          cullingMargin: 10,
          drawInSingleWorld: true,
          simplificationTolerance: 0.5,
        ),
      ],
    ];
    _projectionWindow = window;
    _windowZoom = zoom;
    _resetDrawing();
  }

  void _resetDrawing() {
    _drawing = IgnorePointer(
      child: RepaintBoundary(
        child: Stack(fit: StackFit.expand, children: _layers!),
      ),
    );
  }

  Widget? _buildKeyedOverlay() {
    final overlay = widget.overlayChild;
    if (overlay == null) return null;
    return KeyedSubtree(key: _overlaySlotKey, child: overlay);
  }

  void _setNativeGestures(bool enabled) {
    final gestures = widget.externalPointerGestures;
    final notification = ++_gestureNotification;
    if (gestures == null || gestures.value == enabled) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || notification != _gestureNotification) return;
      gestures.value = enabled && _nativeMap != null && _mapLibreRenderedFrame;
    });
  }

  void _releaseNativeCamera() {
    _interactionController?.removeListener(_syncNativeCamera);
    _interactionController = null;
    _nativeMap = null;
    _lastRequestedCamera = null;
    _initialNativeCamera = null;
    _cameraMovePending = false;
    _nativeGestureLongitude = null;
    if (_firstGestureProbeEnabled) _firstGestureFrame.end();
    _lastNativeShownCamera = null;
    _setNativeGestures(false);
  }

  void _syncNativeCamera() {
    final controller = _interactionController;
    final native = _nativeMap;
    if (_mirroringGesture ||
        controller == null ||
        native == null ||
        _cameraMovePending) {
      return;
    }
    final camera = mapLibreCameraFromFlutterMap(controller.camera);
    if (_lastRequestedCamera == camera) return;
    if (_firstGestureProbeEnabled) _firstGestureFrame.end();
    _nativeGestureLongitude = null;
    _lastRequestedCamera = camera;
    _cameraMovePending = true;
    unawaited(
      native
          .moveCamera(camera.toCameraUpdate())
          .catchError(
            (Object error) =>
                debugPrint('MapLibre camera update failed: $error'),
          )
          .whenComplete(() {
            if (!identical(native, _nativeMap)) return;
            _cameraMovePending = false;
            _syncNativeCamera();
          }),
    );
  }

  void _mirrorGestureCamera(ml.CameraPosition camera) {
    final controller = _interactionController;
    if (controller == null) return;
    final longitude = camera.center.lon;
    if (!camera.center.lat.isFinite ||
        !longitude.isFinite ||
        !camera.zoom.isFinite) {
      return;
    }
    final unwrapped = WorldWrap.longitudeClosestTo(
      longitude,
      _nativeGestureLongitude ?? controller.camera.center.longitude,
    );
    // FlutterMap may canonicalize the controller longitude on write-back.
    // Keep the rendered world reference until an actual programmatic move.
    _nativeGestureLongitude = unwrapped;
    _mirroringGesture = true;
    try {
      controller.moveRaw(
        LatLng(camera.center.lat, WorldWrap.normalizeLongitude(unwrapped)),
        camera.zoom + 1,
        hasGesture: true,
        source: MapEventSource.onDrag,
      );
      _lastRequestedCamera = mapLibreCameraFromFlutterMap(controller.camera);
    } finally {
      _mirroringGesture = false;
    }
  }

  Widget _buildMapLibreChild(
    MapCamera camera,
    MapController controller,
    MapOptions mapOptions, {
    required bool mountOverlayInsideMapLibre,
  }) {
    final style = _mapStyle;
    if (style == null) {
      _loadMapLibreStyle();
      return const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    _armMapLibreInitGuards();
    final syncedOverlay = mountOverlayInsideMapLibre
        ? _buildKeyedOverlay()
        : null;
    final gpuController = _gpuOverlayController;
    final nativeGestures =
        widget.directNativeHost ||
        (widget.externalPointerGestures != null && mountOverlayInsideMapLibre);
    _setNativeGestures(nativeGestures);
    final initialCamera = _initialNativeCamera ??= mapLibreCameraFromFlutterMap(
      camera,
    );
    final mapWidget = ml.MapLibreMap(
      options: ml.MapOptions(
        style: style,
        initCamera: initialCamera.toCameraUpdate(),
        minZoom: (camera.minZoom ?? 1) - 1,
        maxZoom: (camera.maxZoom ?? 23) - 1,
        movements: const ml.MapMovements(rotate: false, pitch: false),
        gestures: nativeGestures
            ? const ml.MapGestures(secondaryDrag: false, twoFingerDrag: false)
            : const ml.MapGestures.none(),
      ),
      onMapCreated: (native) {
        if (!mounted) return;
        _mapLibreCreated = true;
        _nativeMap = native;
        _lastRequestedCamera = initialCamera;
        _interactionController = controller as MapControllerImpl;
        _interactionController!.addListener(_syncNativeCamera);
        _syncNativeCamera();
      },
      onCameraMoveStart: !nativeGestures
          ? null
          : (event) {
              if (event.reason == ml.CameraChangeReason.gesture) {
                MapDragTrace.mark('RQ/camera.gestureStart');
                if (_firstGestureProbeEnabled) {
                  _firstGestureFrame.begin(_lastNativeShownCamera);
                }
                _nativeGestureLongitude ??=
                    _interactionController?.camera.center.longitude;
                _interactionController?.moveStarted(MapEventSource.dragStart);
              }
            },
      onCameraMove: !nativeGestures
          ? null
          : (event) {
              final reference = _nativeGestureLongitude;
              final longitude = event.camera.center.lon;
              if (event.reason == ml.CameraChangeReason.gesture &&
                  reference != null &&
                  longitude.isFinite) {
                MapDragTrace.mark('RQ/camera.gestureMove');
                _requestFirstGestureWake(event.camera);
                // Only track the world copy. Do not rebuild or drive Flutter's
                // map controller from the *requested* native camera.
                _nativeGestureLongitude = WorldWrap.longitudeClosestTo(
                  longitude,
                  reference,
                );
              }
            },
      onCameraMoveEnd: !nativeGestures
          ? null
          : (event) {
              if (event.reason == ml.CameraChangeReason.gesture) {
                MapDragTrace.mark('RQ/camera.gestureEnd');
                if (_firstGestureProbeEnabled) _firstGestureFrame.end();
                _mirrorGestureCamera(event.camera);
                _interactionController?.moveEnded(MapEventSource.dragEnd);
              }
            },
      onClick: !nativeGestures
          ? null
          : (event) {
              final renderBox = context.findRenderObject() as RenderBox?;
              final relative = event.screenPoint;
              _interactionController?.tapped(
                MapEventSource.tap,
                TapPosition(
                  renderBox?.localToGlobal(relative) ?? relative,
                  relative,
                ),
                LatLng(event.point.lat, event.point.lon),
              );
            },
      onIdle: (_) => _gpuOverlayController?.notifyRasterMapIdle(),
      onStyleLoaded: (styleController) {
        if (!mounted) return;
        _disposeGpuOverlayController();
        setState(() {
          if (RuntimeRenderingProbe.mapBisectEnabled)
            RuntimeRenderingProbe.bindBisectStyle(styleController);
          _gpuOverlayController = VectorBasemapGpuOverlayController(
            styleController,
            nativeMap: _nativeMap,
          )..weatherRasterOutsideWebViewport = (bounds) {
          if (!kIsWeb) return false;
          final displayed = _interactionController?.camera;
          if (displayed == null || displayed.rotation != 0) return false;
          final viewport = displayed.visibleBounds;
          if (viewport.east < viewport.west ||
              !viewport.east.isFinite || !viewport.west.isFinite) return false;
          return viewport.north < bounds[1] || viewport.south > bounds[3] ||
              ((viewport.west - bounds[2]) / 360).ceil() >
              ((viewport.east - bounds[0]) / 360).floor();
        };
        });
      },
      onRenderFrame: _mapLibreRenderedFrame
          ? null
          : (_) {
              if (!_mapLibreRenderedFrame) {
                _cancelMapLibreInitGuards();
                if (mounted) {
                  setState(() {
                    _mapLibreRenderedFrame = true;
                  });
                } else {
                  _mapLibreRenderedFrame = true;
                }
              }
            },
      onContextLost: (_) {
        _contextLostTimer?.cancel();
        _contextLostTimer = Timer(const Duration(seconds: 2), () {
          if (mounted) {
            _fallbackToCpuCanvas('GPU rendering context lost');
          }
        });
      },
      onContextRestored: (_) {
        _contextLostTimer?.cancel();
        _contextLostTimer = null;
      },
      onError: (event) {
        if (!_mapLibreRenderedFrame) {
          _fallbackToCpuCanvas('MapLibre error: ${event.message}');
        } else {
          debugPrint('VectorBasemapLayer MapLibre warning: ${event.message}');
        }
      },
      children: [
        if (syncedOverlay != null)
          _MapLibreSyncedCameraScope(
            outerCamera: camera,
            longitudeReference: () => _nativeGestureLongitude,
            onNativeShownCamera: _firstGestureProbeEnabled
                ? _observeNativeShownCamera
                : null,
            outerController: controller,
            outerOptions: mapOptions,
            gpuOverlayController: gpuController,
            allowGpuWeatherRasters: widget.allowGpuWeatherRasters,
            allowGpuIntensityFills: widget.allowGpuIntensityFills,
            allowGpuFaults: widget.allowGpuFaults,
            allowGpuStationDots: widget.allowGpuStationDots,
            child: TranslucentPointer(
              translucent: nativeGestures,
              child: syncedOverlay,
            ),
          ),
      ],
    );
    return IgnorePointer(
      ignoring: !widget.directNativeHost && syncedOverlay == null,
      child: mapWidget,
    );
  }

  Widget _buildCpuCanvasChild(MapCamera camera) {
    if (_polygons != null) _prepareWindow(camera);
    return _drawing ??
        Center(
          child: _cpuFailed
              ? IconButton(
                  tooltip: '底图加载失败，重新加载',
                  onPressed: () {
                    setState(() => _cpuFailed = false);
                    _loadCpuCanvas();
                  },
                  icon: const Icon(Icons.refresh, color: Colors.white70),
                )
              : const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
        );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.retainGraphics) {
      final overlay = _buildKeyedOverlay() ?? const SizedBox.shrink();
      return widget.directNativeHost
          ? VectorBasemapOverlayBackendScope(
              useNativeLayers: true,
              child: overlay,
            )
          : overlay;
    }
    final camera = MapCamera.of(context);
    final controller = MapController.of(context);
    final mapOptions = MapOptions.of(context);
    return ValueListenableBuilder<ProbePainting>(
      valueListenable: RuntimeRenderingProbe.painting,
      builder: (context, probeMode, _) {
        final hideAll = probeMode == ProbePainting.none;
        final hideBasemap =
            hideAll || probeMode == ProbePainting.withoutBasemap;
        final useMapLibre = activeBackend == VectorBasemapBackend.mapLibreGpu;
        final mountOverlayInsideMapLibre =
            useMapLibre &&
            !hideBasemap &&
            widget.overlayChild != null &&
            _mapLibreRenderedFrame &&
            _mapStyle != null;
        final basemapChild = useMapLibre
            ? _buildMapLibreChild(
                camera,
                controller,
                mapOptions,
                mountOverlayInsideMapLibre: mountOverlayInsideMapLibre,
              )
            : _buildCpuCanvasChild(camera);
        final basemapSurface = ColoredBox(
          color: VectorBasemapLayer.oceanColor,
          child: basemapChild,
        );
        final overlay = mountOverlayInsideMapLibre
            ? null
            : _buildKeyedOverlay();
        return VectorBasemapOverlayBackendScope(
          useNativeLayers: useMapLibre,
          child: VectorBasemapRasterBackendScope(native: useMapLibre && widget.allowGpuWeatherRasters, child: Stack(
          fit: StackFit.expand,
          children: [
            Offstage(offstage: hideBasemap, child: basemapSurface),
            if (overlay != null) Offstage(offstage: hideAll, child: overlay),
          ],
        )));
      },
    );
  }
}

/// Bridges MapLibre's frame-presented [ml.CameraPosition] (`_onFrameShown`)
/// back into `flutter_map`'s [MapInheritedModel] so all overlay widgets paint
/// from the presented view, including tiled overlays that consume map events.
class _MapLibreSyncedCameraScope extends StatefulWidget {
  const _MapLibreSyncedCameraScope({
    required this.outerCamera,
    required this.longitudeReference,
    this.onNativeShownCamera,
    required this.outerController,
    required this.outerOptions,
    required this.gpuOverlayController,
    required this.allowGpuWeatherRasters,
    required this.allowGpuIntensityFills,
    required this.allowGpuFaults,
    required this.allowGpuStationDots,
    required this.child,
  });

  final MapCamera outerCamera;
  final double? Function() longitudeReference;
  final ValueChanged<ml.CameraPosition>? onNativeShownCamera;
  final MapController outerController;
  final MapOptions outerOptions;
  final VectorBasemapGpuOverlayController? gpuOverlayController;
  final bool allowGpuWeatherRasters;
  final bool allowGpuIntensityFills;
  final bool allowGpuFaults;
  final bool allowGpuStationDots;
  final Widget child;

  @override
  State<_MapLibreSyncedCameraScope> createState() =>
      _MapLibreSyncedCameraScopeState();
}

class _MapLibreSyncedCameraScopeState
    extends State<_MapLibreSyncedCameraScope> {
  final _tileEvents = StreamController<MapEvent>.broadcast();
  MapCamera? _presentedCamera;

  @override
  void dispose() {
    unawaited(_tileEvents.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shown = ml.CameraPosition.maybeOf(context);
    final previousCamera = _presentedCamera;
    final syncedCamera = mapCameraForPresentedNativeFrame(
      widget.outerCamera,
      shown,
      longitudeReference: widget.longitudeReference(),
      previous: previousCamera,
    );
    // A cold first frame may exactly equal the outer camera; it is still
    // a valid already-shown baseline for the first recognized gesture.
    if (shown != null) widget.onNativeShownCamera?.call(shown);
    if (syncedCamera != previousCamera) {
      MapDragTrace.mark('RQ/camera.nativeFrameObserved');
      _presentedCamera = syncedCamera;
      if (previousCamera != null && _tileEvents.hasListener) {
        _tileEvents.add(
          MapEventMove(
            oldCamera: previousCamera,
            camera: syncedCamera,
            source: MapEventSource.mapController,
          ),
        );
      }
    }
    final gpuController = widget.gpuOverlayController;
    final scopedChild = gpuController != null && !gpuController.isDisposed
        ? VectorBasemapGpuOverlayScope(
            controller: gpuController,
            allowWeatherRasters: widget.allowGpuWeatherRasters,
            allowIntensityFills: widget.allowGpuIntensityFills,
            allowFaults: widget.allowGpuFaults,
            allowStationDots: widget.allowGpuStationDots,
            child: widget.child,
          )
        : widget.child;
    return MapInheritedModel(
      camera: syncedCamera,
      controller: widget.outerController,
      options: widget.outerOptions,
      tileEvents: _tileEvents.stream,
      child: scopedChild,
    );
  }
}

/// Transforms the actual native frame, not the input/requested camera.
///
/// Native uses 512 px tiles and may report a wrapped longitude. During a drag,
/// [longitudeReference] is kept in the current world by successive native
/// gesture events; programmatic moves instead use the outer target.
@visibleForTesting
MapCamera mapCameraForPresentedNativeFrame(
  MapCamera outer,
  ml.CameraPosition? shown, {
  double? longitudeReference,
  MapCamera? previous,
}) {
  if (shown == null) return outer;
  final latitude = shown.center.lat;
  final longitude = shown.center.lon;
  final zoom = shown.zoom + 1;
  final rotation = -shown.bearing;
  if (!latitude.isFinite ||
      !longitude.isFinite ||
      !zoom.isFinite ||
      !rotation.isFinite) {
    return previous ?? outer;
  }
  final lat = latitude.clamp(-85.05112878, 85.05112878);
  final lon = WorldWrap.longitudeClosestTo(
    longitude,
    longitudeReference ?? outer.center.longitude,
  );
  if (previous != null &&
      previous.center.latitude == lat &&
      previous.center.longitude == lon &&
      previous.zoom == zoom &&
      previous.rotation == rotation &&
      previous.crs == outer.crs &&
      previous.nonRotatedSize == outer.nonRotatedSize &&
      previous.minZoom == outer.minZoom &&
      previous.maxZoom == outer.maxZoom) {
    // Geometry derived from a MapCamera is lazy. Keep its caches when a
    // stationary native frame redraws for a source, tile or style update.
    return previous;
  }
  return MapCamera(
    crs: outer.crs,
    center: LatLng(lat, lon),
    zoom: zoom,
    rotation: rotation,
    nonRotatedSize: outer.nonRotatedSize,
    minZoom: outer.minZoom,
    maxZoom: outer.maxZoom,
  );
}

/// Reuse existing place labels without loading the legacy boundary geometry.
///
/// When MapLibre GPU basemap rendering is active, all 85 shadowed place-label
/// sprites are uploaded once into MapLibre's GPU atlas and drawn natively via
/// `SymbolStyleLayer` (`0 px` drift on pan/zoom and zero Dart work per frame).
/// On CPU Canvas or tests, falls back to the cached sprite Canvas painter.
class VectorBasemapLabels extends StatefulWidget {
  const VectorBasemapLabels({super.key});

  @override
  State<VectorBasemapLabels> createState() => _VectorBasemapLabelsState();
}

class _VectorBasemapLabelsState extends State<VectorBasemapLabels> {
  static int _nextGroupSeq = 0;

  late final String _groupId = 'basemap_lbl_${++_nextGroupSeq}';
  VectorBasemapGpuOverlayController? _activeController;
  double? _uploadedDpr;
  bool _gpuCommitted = false;
  int _syncGeneration = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuLabels();
  }

  @override
  void dispose() {
    _syncGeneration++;
    final controller = _activeController;
    _activeController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_groupId));
    }
    super.dispose();
  }

  static ({ui.Image image, double pixelRatio, bool sdf}) _rasterizeLabelImage(
    String name,
    double quantDpr,
  ) {
    final tp = TextPainter(
      text: TextSpan(
        text: name,
        style: _VectorBasemapLabelsPainter._labelStyle,
      ),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout(maxWidth: _VectorBasemapLabelsPainter._maxLogicalWidth);
    const pad = _VectorBasemapLabelsPainter._shadowPad;
    final logicalW = tp.width + pad * 2;
    final logicalH = tp.height + pad * 2;
    final pixelW = math.max(1, (logicalW * quantDpr).ceil());
    final pixelH = math.max(1, (logicalH * quantDpr).ceil());
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(quantDpr, quantDpr);
    tp.paint(canvas, const Offset(pad, pad));
    tp.dispose();
    final picture = recorder.endRecording();
    final image = picture.toImageSync(pixelW, pixelH);
    picture.dispose();
    return (image: image, pixelRatio: quantDpr, sdf: false);
  }

  void _syncGpuLabels() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller = gpuScope != null && !gpuScope.controller.isDisposed
        ? gpuScope.controller
        : null;

    if (!identical(controller, _activeController)) {
      final previous = _activeController;
      _activeController = controller;
      _uploadedDpr = null;
      _syncGeneration++;
      _gpuCommitted = false;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_groupId));
      }
    }

    if (controller == null) return;

    final rawDpr = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0);
    final quantDpr = (rawDpr * 4).round() / 4;
    if (_uploadedDpr == quantDpr && _gpuCommitted) return;

    _uploadedDpr = quantDpr;
    final generation = ++_syncGeneration;
    final dprTag = quantDpr.toStringAsFixed(2);
    final labels = BoundaryService.overviewLabels;

    final builders =
        <
          String,
          FutureOr<({ui.Image image, double pixelRatio, bool sdf})> Function()
        >{};
    final features = <Map<String, Object?>>[];
    for (var i = 0; i < labels.length; i++) {
      final label = labels[i];
      final lat = label.coord.latitude;
      final lon = label.coord.longitude;
      if (!lat.isFinite || !lon.isFinite) continue;
      final imageId = 'rq_bmlbl_${dprTag}_$i';
      if (!controller.hasRegisteredImage(imageId)) {
        final name = label.name;
        builders[imageId] = () => _rasterizeLabelImage(name, quantDpr);
      }
      features.add({
        'type': 'Feature',
        'geometry': {
          'type': 'Point',
          'coordinates': [lon, lat],
        },
        'properties': {
          'img': imageId,
          'lvl': label.level == LabelLevel.province ? 'p' : 'c',
        },
      });
    }
    final geoJson = {'type': 'FeatureCollection', 'features': features};

    unawaited(
      Future<bool>(() async {
        if (builders.isNotEmpty) {
          final imagesOk = await controller.ensureImages(builders);
          if (!imagesOk) return false;
        }
        return controller.upsertGeoJsonGroup(
          groupId: _groupId,
          slot: VectorBasemapGpuLayerSlot.basemapLabels,
          data: ml.GeoJsonData.json(geoJson),
          buildLayers: (sourceId) => [
            ml.SymbolStyleLayer(
              id: 'rq_lyr_${_groupId}_province',
              sourceId: sourceId,
              minZoom: 4.0,
              maxZoom: 7.0,
              filter: const ml.Expression<bool>.raw([
                '==',
                ['get', 'lvl'],
                'p',
              ]),
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconAllowOverlap: const ml.Literal(true),
              iconIgnorePlacement: const ml.Literal(true),
              iconAnchor: const ml.Literal(ml.IconAnchor.center),
              iconPitchAlignment: const ml.Literal(
                ml.IconPitchAlignment.viewport,
              ),
              iconRotationAlignment: const ml.Literal(
                ml.IconRotationAlignment.viewport,
              ),
            ),
            ml.SymbolStyleLayer(
              id: 'rq_lyr_${_groupId}_city',
              sourceId: sourceId,
              minZoom: 7.0,
              filter: const ml.Expression<bool>.raw([
                '==',
                ['get', 'lvl'],
                'c',
              ]),
              iconImage: const ml.Expression<String>.raw(['get', 'img']),
              iconAllowOverlap: const ml.Literal(true),
              iconIgnorePlacement: const ml.Literal(true),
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
        if (ok != _gpuCommitted) {
          setState(() => _gpuCommitted = ok);
        }
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }
    final camera = MapCamera.of(context);
    if (camera.zoom < 5) return const SizedBox.shrink();
    final level = camera.zoom < 8 ? LabelLevel.province : LabelLevel.city;
    final dpr = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0);
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _VectorBasemapLabelsPainter(
            camera: camera,
            level: level,
            devicePixelRatio: dpr,
          ),
          size: Size.infinite,
        ),
      ),
    );
  }
}

class _LabelSprite {
  const _LabelSprite(this.image, this.logicalSize);
  final ui.Image image;
  final Size logicalSize;
}

class _VectorBasemapLabelsPainter extends CustomPainter {
  _VectorBasemapLabelsPainter({
    required this.camera,
    required this.level,
    required this.devicePixelRatio,
  });

  final MapCamera camera;
  final LabelLevel level;
  final double devicePixelRatio;

  static const double _maxLogicalWidth = 90;
  static const double _shadowPad = 4;
  static const int _maxCachedSprites = 512;
  static final Map<String, _LabelSprite> _spriteCache = {};
  static final Paint _spritePaint = Paint()..filterQuality = FilterQuality.low;

  static const TextStyle _labelStyle = TextStyle(
    fontSize: 12,
    color: Color(0xCCEEEEEE),
    fontWeight: FontWeight.w500,
    decoration: TextDecoration.none,
    shadows: [Shadow(color: Colors.black, blurRadius: 3)],
  );

  static _LabelSprite _spriteFor(String name, double dpr) {
    final quantDpr = (dpr * 4).round() / 4;
    final key = '$quantDpr|$name';
    final cached = _spriteCache[key];
    if (cached != null) return cached;
    if (_spriteCache.length >= _maxCachedSprites) {
      final oldestKey = _spriteCache.keys.first;
      _spriteCache.remove(oldestKey)?.image.dispose();
    }
    final tp = TextPainter(
      text: TextSpan(text: name, style: _labelStyle),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout(maxWidth: _maxLogicalWidth);
    final logicalW = tp.width + _shadowPad * 2;
    final logicalH = tp.height + _shadowPad * 2;
    final pixelW = math.max(1, (logicalW * quantDpr).ceil());
    final pixelH = math.max(1, (logicalH * quantDpr).ceil());
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(quantDpr, quantDpr);
    tp.paint(canvas, const Offset(_shadowPad, _shadowPad));
    final picture = recorder.endRecording();
    final image = picture.toImageSync(pixelW, pixelH);
    picture.dispose();
    final sprite = _LabelSprite(image, Size(logicalW, logicalH));
    _spriteCache[key] = sprite;
    return sprite;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = camera.visibleBounds;
    for (final label in BoundaryService.overviewLabels) {
      if (label.level != level || !bounds.contains(label.coord)) continue;
      final center = camera.latLngToScreenOffset(label.coord);
      if (center.dx < -_maxLogicalWidth ||
          center.dx > size.width + _maxLogicalWidth ||
          center.dy < -30 ||
          center.dy > size.height + 30) {
        continue;
      }
      final sprite = _spriteFor(label.name, devicePixelRatio);
      final dst = Rect.fromCenter(
        center: center,
        width: sprite.logicalSize.width,
        height: sprite.logicalSize.height,
      );
      final src = Rect.fromLTWH(
        0,
        0,
        sprite.image.width.toDouble(),
        sprite.image.height.toDouble(),
      );
      canvas.drawImageRect(sprite.image, src, dst, _spritePaint);
    }
  }

  @override
  bool shouldRepaint(_VectorBasemapLabelsPainter oldDelegate) =>
      oldDelegate.camera != camera ||
      oldDelegate.level != level ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}
