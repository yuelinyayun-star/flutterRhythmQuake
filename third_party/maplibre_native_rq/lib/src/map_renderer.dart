import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:maplibre_native/src/android/android_target.dart';
import 'package:maplibre_native/src/darwin/darwin_target.dart';
import 'package:maplibre_native/src/database.dart';
import 'package:maplibre_native/src/desktop/desktop_target.dart';
import 'package:maplibre_native/src/frame_target.dart';
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart';
import 'package:maplibre_platform_interface/maplibre_platform_interface.dart'
    show MapLibreLog, MapLogCategory, MapLogMessage, MapLogSeverity;

/// The render backends the current platform's plugin integrates, by name.
/// The C library must carry one of them.
Map<String, RenderBackendFlag> _pluginBackends() {
  if (Platform.isAndroid) {
    return {
      'OpenGL ES': RenderBackendFlag.openGl,
      'Vulkan': RenderBackendFlag.vulkan,
    };
  }
  if (Platform.isIOS || Platform.isMacOS) {
    return {'Metal': RenderBackendFlag.metal};
  }
  return {'Vulkan': RenderBackendFlag.vulkan};
}

/// Creates the frame target of the current platform. Only iOS and macOS draw
/// CJK ideographs, kana and Hangul with [localIdeographFontFamily].
FrameTarget _createTarget(
  LogicalExtent extent, {
  String? localIdeographFontFamily,
}) {
  final mask = supportedRenderBackendMask();
  final backends = _pluginBackends();
  if (!backends.values.any(mask.contains)) {
    throw UnsupportedError(
      'maplibre_native on ${Platform.operatingSystem} renders through '
      '${backends.keys.join(' or ')}, but the MapLibre Native C library was '
      'built for another backend. Remove '
      'hooks.user_defines.maplibre_native_ffi.backend for this build.',
    );
  }
  if (Platform.isAndroid) return createAndroidTarget(extent);
  if (Platform.isIOS || Platform.isMacOS) {
    return createDarwinTarget(
      extent,
      localIdeographFontFamily: localIdeographFontFamily,
    );
  }
  return createDesktopTarget(extent);
}

/// Renders one MapLibre map into a Flutter texture.
///
/// The [FrameTarget] of each platform decides how frames reach Flutter: see
/// `createDesktopTarget` (Windows and Linux), `createAndroidTarget`, and
/// `createDarwinTarget` (iOS and macOS). The renderer drives the session the
/// same way on every platform: it demands a frame, hands each rendered one to
/// its target, and demands the next.
final class MapRenderer implements FrameTargetHost {
  MapRenderer._(
    this._runtime,
    this._map,
    this._session,
    this._target,
    this._extent,
  ) {
    _target.host = this;
  }

  final RuntimeHandle _runtime;
  final MapHandle _map;
  RenderSessionHandle _session;
  final FrameTarget _target;

  /// The Flutter texture id to show in a `Texture` widget. It can change
  /// over the renderer's life: on iOS and macOS, a map that wakes shows a new
  /// texture, and [onTextureChanged] runs then; see [setAsleep].
  int get textureId => _target.textureId;

  /// Whether frames reach Flutter without a CPU copy.
  bool get isZeroCopy => _target.isZeroCopy;

  var _nextToken = 1;
  int? _pendingToken;
  var _disposed = false;
  LogicalExtent _extent;
  LogicalExtent? _pendingExtent;
  var _resizing = false;

  /// Serializes frame presentation and target changes, because a frame must
  /// not be acquired while the session replaces its target.
  Future<void> _gpuQueue = Future.value();

  /// The map, for camera, style, and projection calls.
  MapHandle get map => _map;

  /// Queries the features rendered at [geometry], in logical pixels. The
  /// C API answers asynchronously from the session's latest frame. Finds
  /// none while the renderer sleeps, see [querySession].
  Future<List<RenderedFeature>> queryRenderedFeatures(
    RenderedQueryGeometry geometry, {
    List<String>? layerIds,
    Object? filter,
  }) async =>
      await querySession(
        (session) => session.queryRenderedFeatures(
          geometry,
          options: layerIds == null && filter == null
              ? null
              : RenderedFeatureQueryOptions(layerIds: layerIds, filter: filter),
        ),
      ) ??
      const [];

  /// Queries the features that the source [sourceId] loaded for rendering.
  /// Finds none while the renderer sleeps, see [querySession].
  Future<List<SourceFeature>> querySourceFeatures(
    String sourceId, {
    List<String>? sourceLayerIds,
    Object? filter,
  }) async =>
      await querySession(
        (session) => session.querySourceFeatures(
          sourceId,
          options: sourceLayerIds == null && filter == null
              ? null
              : SourceFeatureQueryOptions(
                  sourceLayerIds: sourceLayerIds,
                  filter: filter,
                ),
        ),
      ) ??
      const [];

  /// The session, for queries of its latest frame, such as clusters of a
  /// GeoJSON source, or null while the renderer sleeps and has none.
  RenderSessionHandle? get session => _asleep ? null : _session;

  /// Asks the session [query], or returns null while the renderer sleeps,
  /// also when a sleep releases the session before it answers.
  Future<T?> querySession<T>(
    Future<T> Function(RenderSessionHandle session) query,
  ) async {
    final session = this.session;
    if (session == null) return null;
    try {
      return await query(session);
    } on Object {
      if (_asleep || !identical(session, _session)) return null;
      rethrow;
    }
  }

  @override
  bool get disposed => _disposed;

  /// The current logical extent of the map.
  @override
  LogicalExtent get extent => _pendingExtent ?? _extent;

  /// Receives every runtime event the map queues.
  void Function(RuntimeEvent event)? onEvent;

  /// Receives the projection and render result of each frame once
  /// Flutter can show it, so overlays can follow what is on screen rather than
  /// the latest camera, which the map image reaches a frame or two later. The
  /// projection converts for the view the frame drew, and the receiver owns
  /// it.
  ///
  /// On Windows, Linux, iOS, and macOS Flutter shows the frame in its next
  /// frame. On Android the frame went to the Surface, and Flutter takes the
  /// newest image there, which is nearly always the same one.
  void Function(MapProjectionHandle projection, RenderFrameResult frame)?
  onFrameShown;

  /// Creates a renderer of [extent] whose map queues the events of
  /// [eventMask], decodes FastPFOR in MLT tiles if [fastPforEnabled] and
  /// draws CJK ideographs, kana and Hangul with [localIdeographFontFamily]
  /// where the platform can, or the style's glyphs when it is null. [setUp] submits the map's first commands, such
  /// as its camera and style, which the map runs once it is created and
  /// before the session renders its first frame. Tests can render into the
  /// target that [createTarget] creates instead of the platform's.
  static Future<MapRenderer> create({
    required LogicalExtent extent,
    required String? localIdeographFontFamily,
    RuntimeEventFlag? eventMask,
    bool fastPforEnabled = false,
    Future<void> Function(MapHandle map)? setUp,
    void Function(RuntimeEvent event)? onEvent,
    void Function(MapProjectionHandle projection, RenderFrameResult frame)?
    onFrameShown,
    @visibleForTesting FrameTarget Function(LogicalExtent extent)? createTarget,
  }) async {
    // Also initializes the platform's graphics context, which Android needs
    // before the C library's first use.
    final target =
        createTarget?.call(extent) ??
        _createTarget(
          extent,
          localIdeographFontFamily: localIdeographFontFamily,
        );

    // Wakes can arrive before the renderer exists; their work waits for the
    // next wake then. Events are delivered once, so the ones that arrive
    // before the renderer starts are kept until then.
    MapRenderer? renderer;
    final early = <RuntimeEvent>[];
    RuntimeHandle? runtime;
    MapHandle? map;
    final RenderSessionHandle session;
    try {
      runtime = await createRuntime();
      await runtime.setEventHandler(
        RuntimeEventHandler(
          callback: (events) => renderer?._started ?? false
              ? renderer!._onEvents(events)
              : early.addAll(events),
        ),
      );
      map = runtime.createMap(
        MapOptions(
          initialExtent: extent,
          eventMask: eventMask,
          fastPforEnabled: fastPforEnabled,
        ),
      );
      // Commands run once the map is created, so they need not wait for it.
      await Future.wait([map.ready, ?setUp?.call(map)]);
      session = target.attach(
        map,
        extent,
        Wake(callback: () => renderer?._drainFrames()),
      );
      try {
        await session.ready;
      } on Object {
        await target.endSession(session);
        rethrow;
      }
    } on Object {
      await map?.release();
      await runtime?.release();
      target.dispose();
      rethrow;
    }

    return renderer = MapRenderer._(runtime, map, session, target, extent)
      ..onEvent = onEvent
      ..onFrameShown = onFrameShown
      .._early = early
      ..demandFrame();
  }

  var _started = false;
  List<RuntimeEvent> _early = const [];

  /// Delivers the events that arrived before the renderer existed to
  /// [onEvent], and from then on every event as it arrives.
  void start() {
    if (_started) return;
    _started = true;
    final early = _early;
    _early = const [];
    _onEvents(early);
  }

  /// Runs [action] after every earlier queued GPU action.
  @override
  Future<T> onGpuQueue<T>(Future<T> Function() action) {
    final result = _gpuQueue.then((_) => action());
    _gpuQueue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Resizes the map and its texture. Resizes that arrive while one is in
  /// flight collapse into the latest.
  void resize(LogicalExtent extent) {
    if (extent == (_pendingExtent ?? _extent)) return;
    _pendingExtent = extent;
    if (_resizing) return;
    unawaited(_applyResizes());
  }

  Future<void> _applyResizes() async {
    _resizing = true;
    try {
      while (_pendingExtent != null && !_disposed) {
        final extent = _pendingExtent!;
        _pendingExtent = null;
        _extent = extent;
        await onGpuQueue(() async {
          // A sleeping renderer takes the extent when it wakes.
          if (!_disposed && !_asleep) await _target.resize(_session, extent);
        });
      }
    } on Object catch (error) {
      debugPrint('maplibre_native: resize failed: $error');
    } finally {
      _resizing = false;
    }
  }

  /// Whether the renderer stops demanding frames. The map, its session and
  /// the texture stay, and the texture keeps the last frame. A demand that is
  /// already armed still renders one more frame. On resume, the next frame
  /// shows the map's latest update. A woken renderer renders until its first
  /// complete frame even while paused, see [setAsleep].
  bool get paused => _paused;
  var _paused = false;
  set paused(bool paused) {
    if (paused == _paused) return;
    _paused = paused;
    if (!paused) demandFrame();
  }

  /// Whether the session is released and the texture given up, see
  /// [setAsleep].
  var _asleep = false;

  /// What the last [setAsleep] asked for, which [_settle] brings the renderer
  /// to on the GPU queue.
  var _wantAsleep = false;

  /// Whether the woken renderer renders even while [paused], as its texture
  /// does not show the whole map yet: until its first complete frame.
  var _owesCompleteFrame = false;

  /// Called after a wake replaced the texture, so the [textureId] shown has to
  /// change with it.
  void Function()? onTextureChanged;

  /// Puts the map to sleep while the app is hidden, or wakes it; the last
  /// call wins however the transitions queued before it interleave.
  ///
  /// Asleep, the session is released, which frees the renderer's GPU memory,
  /// the target gives up its texture where the platform keeps memory for it,
  /// and [session] is null; the map keeps its style, sources and camera.
  /// Awake again, a new session renders the map's loaded data, under a new
  /// [textureId] on iOS and macOS, and renders even while [paused] until its
  /// first complete frame. A wake that fails is logged to [MapLibreLog] and
  /// leaves the renderer asleep, and the next wake tries again. See "A map
  /// sleeps while the app is hidden" in `.agents/decisions/architecture.md`.
  void setAsleep({required bool asleep}) {
    if (asleep == _wantAsleep) return;
    _wantAsleep = asleep;
    unawaited(onGpuQueue(_settle));
  }

  Future<void> _settle() async {
    if (_disposed || _wantAsleep == _asleep) return;
    if (_wantAsleep) {
      _asleep = true;
      _pendingToken = null;
      try {
        await _target.endSession(_session);
      } on Object catch (error) {
        _logError('releasing the render session failed: $error');
      }
      _target.releaseTexture();
      await _turnOffPlacementTransitions();
      return;
    }
    final extent = this.extent;
    RenderSessionHandle? session;
    try {
      _target.restoreTexture();
      session = _target.attach(_map, extent, Wake(callback: _drainFrames));
      await session.ready;
    } on Object catch (error) {
      _logError('waking the map failed: $error');
      if (session != null) {
        try {
          await _target.endSession(session);
        } on Object {
          // The session never rendered.
        }
      }
      _target.releaseTexture();
      // Asleep is where the renderer is, so the next wake tries again.
      _wantAsleep = true;
      return;
    }
    _session = session;
    _extent = extent;
    _pendingExtent = null;
    _asleep = false;
    _owesCompleteFrame = true;
    onTextureChanged?.call();
    demandFrame();
  }

  /// Logs [message] to [MapLibreLog.onMessage], or prints it while no
  /// callback is set, so it is never lost.
  static void _logError(String message) {
    if (MapLibreLog.onMessage == null) {
      debugPrint('maplibre_native: $message');
      return;
    }
    MapLibreLog.log(
      MapLogMessage(
        severity: MapLogSeverity.error,
        category: MapLogCategory.setup,
        message: message,
      ),
    );
  }

  /// Counts the changes of the style's transition options, see
  /// [transitionOptionsSet].
  var _transitionGeneration = 0;

  /// The transition options that the woken map's first idle restores, and
  /// the [_transitionGeneration] they were read at, see
  /// [_turnOffPlacementTransitions].
  (int, StyleTransitionOptions)? _placementRestore;

  /// Tells the renderer that the style's transition options change, before
  /// the map gets them, so it leaves them as they are then: the app set them,
  /// or a newer style brings its own.
  void transitionOptionsSet() => _transitionGeneration++;

  /// Turns placement transitions off while the map sleeps, so that its woken
  /// session shows the labels with the rest of the map; see `ffi-gaps.md`.
  /// The write follows the read only if the options did not change
  /// meanwhile, and a change after it wins by order.
  Future<void> _turnOffPlacementTransitions() async {
    final generation = _transitionGeneration;
    // Still off since an earlier sleep.
    if (_placementRestore?.$1 == generation) return;
    _placementRestore = null;
    try {
      final options = await _map.getStyleTransitionOptions();
      if (generation != _transitionGeneration ||
          options.enablePlacementTransitions == false) {
        return;
      }
      final off = _map.setStyleTransitionOptions(
        options.copyWith(enablePlacementTransitions: false),
      );
      _placementRestore = (generation, options);
      await off;
    } on Object {
      // A map without a loaded style has no labels to place yet.
    }
  }

  /// Writes the transition options back as they were before the sleep, once
  /// the woken map is idle, unless they changed since they were read: they
  /// are then still the ones the sleep wrote, so no read is needed, and a
  /// change after the write wins by order.
  void _restorePlacementTransitions() {
    final restore = _placementRestore;
    if (restore == null || _asleep) return;
    _placementRestore = null;
    final (generation, options) = restore;
    if (generation != _transitionGeneration) return;
    _map.discarding.setStyleTransitionOptions(options);
  }

  /// Arms a demand that renders the map's next update, and waits for one
  /// when there is none yet.
  @override
  void demandFrame() {
    if (_disposed ||
        _asleep ||
        (_paused && !_owesCompleteFrame) ||
        _pendingToken != null ||
        !_target.acceptsFrames) {
      return;
    }
    final token = _nextToken++;
    _pendingToken = token;
    _session.demandFrame(FrameDemand(flags: _target.demandFlags, token: token));
  }

  void _drainFrames() {
    if (_disposed || _asleep) return;
    final session = _session;
    RenderFrameResult? result;
    for (final candidate in session.drainFrameResults()) {
      if (candidate.token == _pendingToken) result = candidate;
    }
    if (result == null) return;
    _pendingToken = null;
    if (result.disposition == RenderResult.rendered) {
      final frame = result;
      unawaited(onGpuQueue(() => _present(session, frame)));
    } else if (result.disposition == RenderResult.targetNotReady) {
      Timer(const Duration(milliseconds: 16), demandFrame);
    } else {
      demandFrame();
    }
  }

  /// Hands the latest frame of [session] to Flutter through the target, then
  /// demands the next one. A session that a sleep released meanwhile
  /// presents nothing.
  Future<void> _present(
    RenderSessionHandle session,
    RenderFrameResult result,
  ) async {
    try {
      if (_disposed || _asleep || !identical(session, _session)) return;
      if (!await _target.present(session) || _disposed) return;
      if (result.mode == RenderMode.full) _owesCompleteFrame = false;
      _showFrame(result);
    } on Object catch (error) {
      debugPrint('maplibre_native: present failed: $error');
    } finally {
      demandFrame();
    }
  }

  /// Hands [frame] and the projection of the view it drew to [onFrameShown]
  /// once the frame reached Flutter.
  void _showFrame(RenderFrameResult frame) {
    final onFrameShown = this.onFrameShown;
    if (_disposed || onFrameShown == null) return;
    onFrameShown(MapProjectionHandle.create(frame.view), frame);
  }

  void _onEvents(List<RuntimeEvent> events) {
    if (_disposed) return;
    if (_placementRestore != null &&
        !_asleep &&
        events.any((event) => event.type == RuntimeEventType.mapIdle)) {
      unawaited(onGpuQueue(() async => _restorePlacementTransitions()));
    }
    final onEvent = this.onEvent;
    if (onEvent == null) return;
    events.forEach(onEvent);
  }

  /// Releases the session, map, runtime, and texture.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    // A frame in presentation is released before the session goes.
    await _gpuQueue;
    if (!_asleep) await _target.endSession(_session);
    await _map.release();
    await _runtime.release();
    _target.dispose();
  }
}
