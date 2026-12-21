import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart';
import 'vector_platform_style_web.dart'
    if (dart.library.ffi) 'vector_platform_style_io.dart' as vectorPlatform;
import 'package:maplibre/maplibre.dart' as ml;

import '../../services/debug/map_drag_trace.dart';
import '../../services/vector_basemap_local_tile_bridge.dart';
import 'weather_raster_pixels.dart';
import 'weather_raster_native_style_stub.dart'
    if (dart.library.ffi) 'weather_raster_native_style.dart' as native_raster;
import 'weather_web_tile_protocol_stub.dart'
    if (dart.library.js_interop) 'weather_web_tile_protocol.dart'
    as web_tiles;

/// Strictly ordered MapLibre GPU overlay slots above the vector basemap.
///
/// Matches the exact bottom-to-top Z-order of `QuakeMapView`:
/// `temperature` -> `basemapLabels` -> `weatherRaster` -> `typhoon` ->
/// `weatherStations` -> `intensityFill` -> `faults` -> `detectionGrids` ->
/// `stationDots` -> `stationIcons` -> `intensityFillBadges` -> `userLocation` ->
/// `volcanoIcons` -> `eventWaves` -> `eventMarkers` -> `weatherAlerts`.
enum VectorBasemapGpuLayerSlot {
  temperature,
  basemapLabels,
  weatherWind,
  weatherRaster,
  typhoon,
  weatherStations,
  intensityFill,
  faults,
  detectionGrids,
  stationDots,
  stationIcons,
  intensityFillBadges,
  usgsShakeMap,
  usgsDyfi,
  cencIr,
  userLocation,
  palertInferenceWave,
  palertInferenceEpicenter,
  palertInferenceMarker,
  niedInferenceCandidate,
  niedInferenceCandidateLabel,
  niedInferenceHyp,
  niedInferenceWave,
  niedInferenceEpicenter,
  niedInferencePhases,
  volcanoIcons,
  sasmex,
  eventWaves,
  eventMarkers,
  tsunamiOriginPtwc,
  tsunamiOriginNtwc,
  tsunamiOriginIncois,
  tsunamiOriginCat,
  tsunamiOriginCwa,
  tsunamiCoastNmefc,
  tsunamiGaugeNmefc,
  tsunamiCoastPtwc,
  tsunamiGaugePtwc,
  tsunamiCoastNtwc,
  tsunamiGaugeNtwc,
  tsunamiCoastIncois,
  tsunamiGaugeIncois,
  tsunamiCoastCat,
  tsunamiGaugeCat,
  tsunamiCoastCwa,
  tsunamiGaugeCwa,
  tsunamiCoastJma,
  tsunamiJmaGauges,
  tsunamiNmefcFallback,
  weatherAlerts,
}

/// Manages MapLibre native GPU GeoJSON, raster-tile, and image sources/layers
/// mounted on top of the vector basemap while enforcing deterministic Z-order
/// across all slots and serialized async source/layer lifecycle.
class VectorBasemapGpuOverlayController {
  VectorBasemapGpuOverlayController(this.style, {this.nativeMap}) {
    // Disable default 300ms symbol placement fade so labels, station badges,
    // and icons stay immediately visible during fast pan/zoom and live updates.
    _serialQueue = _serialQueue.then((_) async {
      if (_disposed) return;
      try {
        // The native method reads options before writing. Keep this awaited
        // once per style; an async continuation would escape style.batch.
        await MapDragTrace.measure(
          'RQ/map.disablePlacementTransitions',
          () => style.setPlacementTransitions(enabled: false),
        );
      } catch (_) {}
    });
  }

  final ml.StyleController style;
  final ml.MapController? nativeMap;
  final Map<String, _ManagedGpuGroup> _groups = {};
  final Set<String> _registeredImages = {};
  final _webWindRemovers = <String, VoidCallback>{};
  final Map<VectorBasemapGpuLayerSlot, List<String>> _slotLayerIds = {
    for (final slot in VectorBasemapGpuLayerSlot.values) slot: <String>[],
  };
  final Set<String> _structuralPending = {};
  final Set<String> _inFlightGeoJsonUpdates = {};
  final Map<String, _PendingGeoJsonUpdate> _pendingGeoJsonUpdates = {};
  final _rasterTickets = <String, int>{};
  final _rasterReleases = <String, void Function()>{};
  int _nextRasterTicket = 0;
  static int _nextBridgeKey = 0;
  bool Function(List<double> bounds)? weatherRasterOutsideWebViewport;
  int _swapRevision = 0;
  bool _disposed = false;
  Future<void> _serialQueue = Future<void>.value();

  bool get isDisposed => _disposed;

  // Direct XYZ tiles need the same projection as locally tiled images.
  // Both occupy style slots, but only owned resources require cleanup.
  bool get hasProjectedWeatherRaster =>
      _slotLayerIds[VectorBasemapGpuLayerSlot.weatherRaster]!.isNotEmpty ||
      _slotLayerIds[VectorBasemapGpuLayerSlot.temperature]!.isNotEmpty;

  bool hasRegisteredImage(String id) => _registeredImages.contains(id);

  /// Uploads any missing sprite images to MapLibre's GPU atlas once per style.
  /// Temporary [ui.Image] objects returned by [builders] are always disposed.
  Future<bool> ensureImages(
    Map<
      String,
      FutureOr<({ui.Image image, double pixelRatio, bool sdf})> Function()
    >
    builders,
  ) {
    if (builders.isEmpty) return Future<bool>.value(!_disposed);
    final completer = Completer<bool>();
    _serialQueue = _serialQueue.then((_) async {
      if (_disposed) {
        completer.complete(false);
        return;
      }
      try {
        for (final entry in builders.entries) {
          if (_disposed) {
            completer.complete(false);
            return;
          }
          if (_registeredImages.contains(entry.key)) continue;
          final built = await entry.value();
          try {
            if (_disposed) {
              completer.complete(false);
              return;
            }
            await style.addImageFromUiImage(
              id: entry.key,
              image: built.image,
              pixelRatio: built.pixelRatio,
              options: ml.StyleImageOptions(sdf: built.sdf),
            );
            _registeredImages.add(entry.key);
          } finally {
            built.image.dispose();
          }
        }
        completer.complete(true);
      } catch (error) {
        debugPrint(
          'VectorBasemapGpuOverlayController.ensureImages fallback: $error',
        );
        completer.complete(false);
      }
    });
    return completer.future;
  }

  /// Uploads any missing Flutter asset images to MapLibre's GPU atlas once per
  /// style.
  Future<bool> ensureAssetImages(
    Map<String, ({String asset, double pixelRatio})> assets,
  ) {
    if (assets.isEmpty) return Future<bool>.value(!_disposed);
    final completer = Completer<bool>();
    _serialQueue = _serialQueue.then((_) async {
      if (_disposed) {
        completer.complete(false);
        return;
      }
      try {
        for (final entry in assets.entries) {
          if (_disposed) {
            completer.complete(false);
            return;
          }
          if (_registeredImages.contains(entry.key)) continue;
          await style.addImageFromAssets(
            id: entry.key,
            asset: entry.value.asset,
            pixelRatio: entry.value.pixelRatio,
          );
          _registeredImages.add(entry.key);
        }
        completer.complete(true);
      } catch (error) {
        debugPrint(
          'VectorBasemapGpuOverlayController.ensureAssetImages fallback: $error',
        );
        completer.complete(false);
      }
    });
    return completer.future;
  }

  /// Mutates style layer properties for an already-created group without
  /// re-uploading GeoJSON data (e.g. toggling EEW epicenter or detection grid
  /// blink opacity). Executes immediately when the group is ready so blinking
  /// never stalls behind heavy GeoJSON uploads.
  Future<bool> updateExistingLayersOnly(
    String groupId,
    void Function(List<ml.StyleLayer> existingLayers) updateExistingLayers,
  ) {
    if (_disposed) return Future<bool>.value(false);
    final immediate = _groups[groupId];
    if (immediate != null && !_structuralPending.contains(groupId)) {
      try {
        updateExistingLayers(immediate.layers);
        return Future<bool>.value(true);
      } catch (error) {
        debugPrint(
          'VectorBasemapGpuOverlayController($groupId) fast layer update failed: $error',
        );
        return Future<bool>.value(false);
      }
    }
    final completer = Completer<bool>();
    _serialQueue = _serialQueue.then((_) async {
      if (_disposed) {
        completer.complete(false);
        return;
      }
      final existing = _groups[groupId];
      if (existing == null) {
        completer.complete(false);
        return;
      }
      try {
        updateExistingLayers(existing.layers);
        completer.complete(true);
      } catch (error) {
        debugPrint(
          'VectorBasemapGpuOverlayController($groupId) layer update failed: $error',
        );
        completer.complete(false);
      }
    });
    return completer.future;
  }

  /// Coalesced latest-wins GeoJSON update for an already-mounted group.
  /// Runs independently of `_serialQueue` so station dots, wave rings, and
  /// other sources never block each other or delay blink toggles.
  Future<bool> _scheduleCoalescedGeoJsonUpdate(
    _ManagedGpuGroup group,
    ml.GeoJsonData data,
    void Function(List<ml.StyleLayer> existingLayers)? updateExistingLayers,
  ) {
    final groupId = group.groupId;
    final completer = Completer<bool>();
    final prevPending = _pendingGeoJsonUpdates[groupId];
    if (prevPending != null && !prevPending.completer.isCompleted) {
      prevPending.completer.complete(true);
    }
    _pendingGeoJsonUpdates[groupId] = _PendingGeoJsonUpdate(
      data: data,
      updateExistingLayers: updateExistingLayers,
      completer: completer,
    );
    if (!_inFlightGeoJsonUpdates.contains(groupId)) {
      unawaited(_drainGeoJsonUpdates(groupId));
    }
    return completer.future;
  }

  Future<void> _drainGeoJsonUpdates(String groupId) async {
    _inFlightGeoJsonUpdates.add(groupId);
    try {
      while (!_disposed) {
        final pending = _pendingGeoJsonUpdates.remove(groupId);
        if (pending == null) break;
        final current = _groups[groupId];
        if (current == null || _structuralPending.contains(groupId)) {
          if (!pending.completer.isCompleted) pending.completer.complete(false);
          break;
        }
        try {
          if (MapDragTrace.enabled) {
            await MapDragTrace.measure(
              'RQ/map.geoJsonSubmit',
              () => MapDragTrace.measure(
                _geoJsonTraceLabel(groupId, current.traceLabel),
                () => style.sources.updateGeoJsonData(
                  current.sourceId,
                  pending.data,
                ),
              ),
            );
          } else {
            await style.sources.updateGeoJsonData(
              current.sourceId,
              pending.data,
            );
          }
          if (_disposed) {
            if (!pending.completer.isCompleted) {
              pending.completer.complete(false);
            }
            break;
          }
          if (pending.updateExistingLayers != null &&
              identical(_groups[groupId], current)) {
            pending.updateExistingLayers!(current.layers);
          }
          if (!pending.completer.isCompleted) pending.completer.complete(true);
        } catch (error) {
          debugPrint(
            'VectorBasemapGpuOverlayController($groupId) updateGeoJsonData failed: $error',
          );
          if (!pending.completer.isCompleted) pending.completer.complete(false);
        }
      }
    } finally {
      _inFlightGeoJsonUpdates.remove(groupId);
    }
  }

  static final _groupSequence = RegExp(r'_\d+$');
  // ATrace caches label pointers for the process. Keep names fixed and never
  // forward caller-provided IDs, sequence numbers, coordinates or payloads.
  static String _geoJsonTraceLabel(String groupId, String? label) =>
      _sourceTraceLabels.contains(label)
      ? 'RQ/map.geoJsonSubmit.$label'
      : _geoJsonTraceLabels[groupId.replaceFirst(_groupSequence, '')] ??
            'RQ/map.geoJsonSubmit.other';

  static const _sourceTraceLabels = {
    'niedDots',
    'niedBadges',
    'cwaDots',
    'cwaBadges',
    'kmaDots',
    'kmaBadges',
    'palertDots',
    'palertBadges',
    'seisjsDots',
    'seisjsBadges',
    'fssnDots',
    'fssnBadges',
    'snetDots',
    'snetBadges',
  };

  static const _geoJsonTraceLabels = {
    'basemap_lbl': 'RQ/map.geoJsonSubmit.basemapLabels',
    'fdsn': 'RQ/map.geoJsonSubmit.fdsn',
    'faults': 'RQ/map.geoJsonSubmit.faults',
    'ifill': 'RQ/map.geoJsonSubmit.intensityFill',
    'lpgm': 'RQ/map.geoJsonSubmit.longPeriod',
    'nied_resident_dots': 'RQ/map.geoJsonSubmit.niedResidentDots',
    'sdots': 'RQ/map.geoJsonSubmit.stationDots',
    'sbadges': 'RQ/map.geoJsonSubmit.stationBadges',
    'sgrid': 'RQ/map.geoJsonSubmit.detectionGrid',
    'tsunami': 'RQ/map.geoJsonSubmit.tsunami',
    'typhoon': 'RQ/map.geoJsonSubmit.typhoon',
    'user_loc': 'RQ/map.geoJsonSubmit.userLocation',
    'ashfall': 'RQ/map.geoJsonSubmit.ashfall',
    'volcano': 'RQ/map.geoJsonSubmit.volcano',
    'wsta': 'RQ/map.geoJsonSubmit.weatherStations',
    'qwave': 'RQ/map.geoJsonSubmit.eewWave',
    'walert_poly': 'RQ/map.geoJsonSubmit.weatherAlertPolygon',
    'walert_bdg': 'RQ/map.geoJsonSubmit.weatherAlertBadge',
  };

  /// Enqueue native commands synchronously, then await all completions *after*
  /// closing the frame group. Never put an async callback inside style.batch.
  Future<void> _batchGeoJsonStructure(
    void Function(List<Future<void>> completions) enqueue,
  ) async {
    final pending = <Future<void>>[];
    try {
      style.batch(() => enqueue(pending));
    } catch (_) {
      // If batch dispatch itself threw, don't abandon Futures already issued.
      try {
        await Future.wait(pending);
      } catch (_) {}
      rethrow;
    }
    await Future.wait(pending);
  }

  static double _geoJsonTolerance(VectorBasemapGpuLayerSlot slot) {
    switch (slot) {
      case VectorBasemapGpuLayerSlot.weatherWind:
      case VectorBasemapGpuLayerSlot.stationDots:
      case VectorBasemapGpuLayerSlot.stationIcons:
      case VectorBasemapGpuLayerSlot.intensityFillBadges:
      case VectorBasemapGpuLayerSlot.basemapLabels:
      case VectorBasemapGpuLayerSlot.weatherStations:
      case VectorBasemapGpuLayerSlot.userLocation:
      case VectorBasemapGpuLayerSlot.palertInferenceWave:
      case VectorBasemapGpuLayerSlot.palertInferenceEpicenter:
      case VectorBasemapGpuLayerSlot.palertInferenceMarker:
      case VectorBasemapGpuLayerSlot.niedInferenceCandidate:
      case VectorBasemapGpuLayerSlot.niedInferenceCandidateLabel:
      case VectorBasemapGpuLayerSlot.niedInferenceHyp:
      case VectorBasemapGpuLayerSlot.niedInferenceWave:
      case VectorBasemapGpuLayerSlot.niedInferenceEpicenter:
      case VectorBasemapGpuLayerSlot.niedInferencePhases:
      case VectorBasemapGpuLayerSlot.volcanoIcons:
      case VectorBasemapGpuLayerSlot.eventMarkers:
      case VectorBasemapGpuLayerSlot.usgsShakeMap:
      case VectorBasemapGpuLayerSlot.usgsDyfi:
      case VectorBasemapGpuLayerSlot.cencIr:
      case VectorBasemapGpuLayerSlot.sasmex:
      case VectorBasemapGpuLayerSlot.tsunamiOriginPtwc:
      case VectorBasemapGpuLayerSlot.tsunamiOriginNtwc:
      case VectorBasemapGpuLayerSlot.tsunamiOriginIncois:
      case VectorBasemapGpuLayerSlot.tsunamiOriginCat:
      case VectorBasemapGpuLayerSlot.tsunamiOriginCwa:
      case VectorBasemapGpuLayerSlot.tsunamiCoastNmefc:
      case VectorBasemapGpuLayerSlot.tsunamiGaugeNmefc:
      case VectorBasemapGpuLayerSlot.tsunamiCoastPtwc:
      case VectorBasemapGpuLayerSlot.tsunamiGaugePtwc:
      case VectorBasemapGpuLayerSlot.tsunamiCoastNtwc:
      case VectorBasemapGpuLayerSlot.tsunamiGaugeNtwc:
      case VectorBasemapGpuLayerSlot.tsunamiCoastIncois:
      case VectorBasemapGpuLayerSlot.tsunamiGaugeIncois:
      case VectorBasemapGpuLayerSlot.tsunamiCoastCat:
      case VectorBasemapGpuLayerSlot.tsunamiGaugeCat:
      case VectorBasemapGpuLayerSlot.tsunamiCoastCwa:
      case VectorBasemapGpuLayerSlot.tsunamiGaugeCwa:
      case VectorBasemapGpuLayerSlot.tsunamiCoastJma:
      case VectorBasemapGpuLayerSlot.tsunamiJmaGauges:
      case VectorBasemapGpuLayerSlot.tsunamiNmefcFallback:
      case VectorBasemapGpuLayerSlot.eventWaves:
      case VectorBasemapGpuLayerSlot.detectionGrids:
        return 0;
      case VectorBasemapGpuLayerSlot.intensityFill:
      case VectorBasemapGpuLayerSlot.faults:
      case VectorBasemapGpuLayerSlot.typhoon:
      case VectorBasemapGpuLayerSlot.weatherAlerts:
      case VectorBasemapGpuLayerSlot.temperature:
      case VectorBasemapGpuLayerSlot.weatherRaster:
        return 0.375;
    }
  }

  bool get usesFdsnWorkerBytes =>
      !kIsWeb &&
      vectorPlatform.supportsNativeVectorUpload(style);

  /// One owner per FDSN group serializes its encode/submit jobs. The empty
  /// source is created only on first mount, so no UI JSON parse on cold mount.
  Future<bool> upsertFdsnWorkerBytes({
    required String groupId,
    required String text,
    required Uint8List bytes,
    required List<ml.StyleLayer> Function(String) buildLayers,
    required bool Function() isCurrent,
  }) => upsertWorkerEncodedGeoJsonGroup(
    groupId: groupId,
    slot: VectorBasemapGpuLayerSlot.stationIcons,
    traceLabel: 'fdsn',
    text: text,
    bytes: bytes,
    buildLayers: buildLayers,
    isCurrent: isCurrent,
  );

  Future<bool> upsertWorkerEncodedGeoJsonGroup({
    required String groupId,
    required VectorBasemapGpuLayerSlot slot,
    required String traceLabel,
    required String text,
    required Uint8List bytes,
    required List<ml.StyleLayer> Function(String) buildLayers,
    required bool Function() isCurrent,
    bool rebuildLayers = false,
  }) async {
    if (!usesFdsnWorkerBytes || _disposed || !isCurrent()) return false;
    if (_groups[groupId] == null || rebuildLayers) {
      final ok = await upsertGeoJsonGroup(
        groupId: groupId,
        slot: slot,
        traceLabel: traceLabel,
        data: const ml.GeoJsonData.json({
          'type': 'FeatureCollection',
          'features': <Object?>[],
        }),
        buildLayers: buildLayers,
        rebuildLayers: rebuildLayers,
      );
      if (!ok) return false;
    }
    final group = _groups[groupId];
    if (_disposed || group == null || !isCurrent()) return false;
    await MapDragTrace.measure(
      'RQ/map.geoJsonSubmit',
      () => MapDragTrace.measure(
        'RQ/map.geoJsonSubmit.$traceLabel',
        () => vectorPlatform.updateWorkerEncodedGeoJson(
          style,
          group.sourceId,
          text,
          bytes,
        ),
      ),
    );
    return !_disposed && identical(_groups[groupId], group) && isCurrent();
  }

  static ({double width, double blur}) windTrailStroke(double pixelRatio) {
    const halfWidth = 1.2;
    final antialias = 1 / pixelRatio;
    return (
      width: (2 * halfWidth - antialias).clamp(0.1, 2.4),
      blur: (halfWidth - antialias).clamp(0.0, halfWidth),
    );
  }

  void updateWindStroke(String groupId, double pixelRatio) {
    final line = _groups[groupId]?.layers.firstOrNull;
    if (_disposed || line is! ml.LineStyleLayer) return;
    final stroke = windTrailStroke(pixelRatio);
    style.batch(() {
      line.width = ml.Literal(stroke.width);
      line.blur = ml.Literal(stroke.blur);
    });
  }

  /// Registers a Web GL wind layer in the same slot ordering as native wind.
  /// The callbacks operate on this style's MapLibre JS instance synchronously.
  Future<bool> mountWebWindLayer({
    required String layerId,
    required void Function(String? belowLayerId) addLayer,
    required void Function() removeLayer,
  }) {
    final result = Completer<bool>();
    const slot = VectorBasemapGpuLayerSlot.weatherWind;
    _serialQueue = _serialQueue.then((_) async {
      if (_disposed || _webWindRemovers.containsKey(layerId)) {
        result.complete(false);
        return;
      }
      final below = _anchorBelowForSlot(slot);
      final anchorId = '${layerId}_slot_anchor';
      try {
        // StyleLayers validates insertion anchors against its own collection.
        // Keep a transparent tracked anchor below the browser-only GL layer.
        await style.layers.add(
          ml.BackgroundStyleLayer(id: anchorId, opacity: const ml.Literal(0)),
          belowLayerId: below,
        );
        if (_disposed) {
          if (style.layers[anchorId] != null) await style.layers.remove(anchorId);
          result.complete(false);
          return;
        }
        addLayer(below);
        _webWindRemovers[layerId] = removeLayer;
        _slotLayerIds[slot]!.add(anchorId);
        result.complete(true);
      } catch (error) {
        _releaseWebWindLayer(layerId, remove: removeLayer);
        try {
          if (style.layers[anchorId] != null) await style.layers.remove(anchorId);
        } catch (_) {}
        debugPrint('Web wind layer $layerId failed to mount: $error');
        result.complete(false);
      }
    });
    return result.future;
  }

  Future<void> removeWebWindLayer(String layerId) {
    return _serialQueue = _serialQueue.then((_) async {
      _releaseWebWindLayer(layerId);
      final anchorId = '${layerId}_slot_anchor';
      if (!_disposed && style.layers[anchorId] != null) {
        await style.layers.remove(anchorId);
      }
    });
  }

  void _releaseWebWindLayer(String layerId, {VoidCallback? remove}) {
    final registered = _webWindRemovers.remove(layerId);
    _slotLayerIds[VectorBasemapGpuLayerSlot.weatherWind]!
        .remove('${layerId}_slot_anchor');
    try {
      (registered ?? remove)?.call();
    } catch (error) {
      debugPrint('Web wind layer $layerId failed to detach: $error');
    }
  }


  /// Mount a resident native vector source for animated wind tiles. Keep it
  /// between the basemap labels and the weather imagery, its CPU slot.
  Future<bool> mountWindGroup({
    required String groupId,
    double pixelRatio = 1,
    required void Function(vectorPlatform.NativeTileId) fetchTile,
    required void Function(vectorPlatform.NativeTileId) cancelTile,
  }) {
    final native = style;
    if (_disposed || !vectorPlatform.supportsNativeVectorUpload(native)) {
      return Future.value(false);
    }
    final ready = Completer<bool>();
    _serialQueue = _serialQueue.then((_) async {
      final source = 'rq_src_$groupId';
      const slot = VectorBasemapGpuLayerSlot.weatherWind;
      final line = ml.LineStyleLayer(
        id: 'rq_lyr_${groupId}_trail',
        sourceId: source,
        sourceLayerId: 'wind',
        color: const ml.Literal(Color(0xfff4fbff)),
        opacity: const ml.Expression<num>.raw([
          '/',
          ['get', 'a'],
          255,
        ]),
        width: const ml.Literal(1.2),
        blur: const ml.Literal(0.6),
        cap: const ml.Literal(ml.LineCap.butt),
      );
      var added = false;
      try {
        if (_disposed) {
          ready.complete(false);
          return;
        }
        await vectorPlatform.addWindVectorSource(
          native, source, fetchTile, cancelTile,
        );
        added = true;
        if (_disposed) {
          await native.sources.remove(source);
          ready.complete(false);
          return;
        }
        await native.layers.add(line, belowLayerId: _anchorBelowForSlot(slot));
        if (_disposed) {
          await native.layers.remove(line.id);
          await native.sources.remove(source);
          ready.complete(false);
          return;
        }
        _groups[groupId] = _ManagedGpuGroup(
          groupId: groupId,
          sourceId: source,
          slot: slot,
          layers: [line],
        );
        _slotLayerIds[slot]!.add(line.id);
        ready.complete(true);
      } catch (error) {
        if (added && native.sources[source] != null) {
          try {
            await native.sources.remove(source);
          } catch (_) {}
        }
        debugPrint('Native wind source failed to mount: $error');
        ready.complete(false);
      }
    });
    return ready.future;
  }

  void updateWindTiles(
    String groupId,
    Map<vectorPlatform.NativeTileId, Uint8List> tiles,
  ) {
    final group = _groups[groupId];
    final native = style;
    if (_disposed ||
        group?.slot != VectorBasemapGpuLayerSlot.weatherWind ||
        !vectorPlatform.supportsNativeVectorUpload(native) ||
        tiles.isEmpty)
      return;
    MapDragTrace.measure('RQ/wind.native.submit', () {
      native.batch(() {
        for (final entry in tiles.entries) {
          vectorPlatform.setWindVectorTile(native, group!.sourceId, entry.key, entry.value);
        }
      });
    });
  }

  /// Enqueues an operation to create or update a GeoJSON source and its
  /// associated style layers in [slot].
  Future<bool> upsertGeoJsonGroup({
    required String groupId,
    required VectorBasemapGpuLayerSlot slot,
    required ml.GeoJsonData data,
    required List<ml.StyleLayer> Function(String sourceId) buildLayers,
    VectorBasemapGpuLayerSlot Function(ml.StyleLayer)? layerSlot,
    String? traceLabel,
    void Function(List<ml.StyleLayer> existingLayers)? updateExistingLayers,
    bool rebuildLayers = false,
  }) {
    if (_disposed) return Future<bool>.value(false);
    final fastExisting = _groups[groupId];
    if (fastExisting != null &&
        !rebuildLayers &&
        !_structuralPending.contains(groupId)) {
      return _scheduleCoalescedGeoJsonUpdate(
        fastExisting,
        data,
        updateExistingLayers,
      );
    }

    _structuralPending.add(groupId);
    final completer = Completer<bool>();
    _serialQueue = _serialQueue.then((_) async {
      if (_disposed) {
        _structuralPending.remove(groupId);
        completer.complete(false);
        return;
      }
      final sourceId = 'rq_src_$groupId';
      try {
        final existing = _groups[groupId];
        if (existing != null && !rebuildLayers) {
          _structuralPending.remove(groupId);
          final ok = await _scheduleCoalescedGeoJsonUpdate(
            existing,
            data,
            updateExistingLayers,
          );
          completer.complete(ok);
          return;
        }

        if (existing != null) {
          await _removeGroupUnlocked(groupId);
          if (_disposed) {
            _structuralPending.remove(groupId);
            completer.complete(false);
            return;
          }
        }

        // Keep MapLibre's default tile depth and buffer. Overscaling a z10
        // tile to z17 also magnifies its coordinate quantization by 128x.
        final source = ml.GeoJsonSource.data(
          id: sourceId,
          data: data,
          tolerance: groupId.startsWith('walert_bdg_') ? 0 : _geoJsonTolerance(slot),
        );
        final layers = buildLayers(sourceId);
        String? anchor(ml.StyleLayer layer) =>
            _anchorBelowForSlot(layerSlot?.call(layer) ?? slot);
        try {
          await MapDragTrace.measure(
            'RQ/map.geoJsonMount',
            () => _batchGeoJsonStructure((pending) {
              pending.add(style.sources.add(source));
              for (final layer in layers) {
                pending.add(
                  style.layers.add(layer, belowLayerId: anchor(layer)),
                );
              }
            }),
          );
        } catch (_) {
          // Dependencies were submitted and checked in order; either the
          // collection rejected them or the backend may have applied a prefix.
          if (!_disposed) {
            try {
              await _batchGeoJsonStructure((pending) {
                for (final layer in layers.reversed) {
                  if (identical(style.layers[layer.id], layer)) {
                    pending.add(style.layers.remove(layer.id));
                  }
                }
                if (identical(style.sources[sourceId], source)) {
                  pending.add(style.sources.remove(sourceId));
                }
              });
            } catch (_) {}
          }
          rethrow;
        }

        if (_disposed) {
          _structuralPending.remove(groupId);
          completer.complete(false);
          return;
        }

        _groups[groupId] = _ManagedGpuGroup(
          groupId: groupId,
          sourceId: sourceId,
          slot: slot,
          layers: layers,
          traceLabel: traceLabel,
        );
        for (final layer in layers) {
          _slotLayerIds[layerSlot?.call(layer) ?? slot]!.add(layer.id);
        }
        _structuralPending.remove(groupId);
        completer.complete(true);
      } catch (error) {
        _structuralPending.remove(groupId);
        debugPrint(
          'VectorBasemapGpuOverlayController($groupId) native submission failed: $error',
        );
        completer.complete(false);
      }
    });
    return completer.future;
  }

  /// Projects the fixed Mercator rectangle onto MapLibre XYZ tiles. No
  /// ImageSource is created, including on unsupported or failed backends.
  Future<bool> upsertProjectedImageFrame({
    required String groupId,
    required VectorBasemapGpuLayerSlot slot,
    required Uint8List bytes,
    required ml.LngLatQuad coordinates,
    required double opacity,
    ml.RasterResampling resampling = ml.RasterResampling.linear,
  }) {
    if (_disposed) return Future.value(false);
    if (!kIsWeb &&
        (native_raster.nativeRasterAccess(style) == null ||
            !VectorBasemapLocalTileBridge.supported)) {
      debugPrint('Weather projected frame $groupId: unsupported map backend');
      return Future.value(false);
    }
    final ticket = _rasterTickets[groupId] = ++_nextRasterTicket;
    return _projectedImageFrame(
      groupId,
      slot,
      bytes,
      coordinates,
      opacity,
      resampling,
      ticket,
    );
  }

  Future<bool> _projectedImageFrame(
    String groupId,
    VectorBasemapGpuLayerSlot slot,
    Uint8List bytes,
    ml.LngLatQuad q,
    double opacity,
    ml.RasterResampling resampling,
    int ticket,
  ) async {
    final bounds = <double>[
      q.topLeft.lon,
      q.bottomLeft.lat,
      q.topRight.lon,
      q.topLeft.lat,
    ];
    WeatherFrameTileWorker? worker;
    final key = 'weather_img_${++_nextBridgeKey}';
    void release() {
      if (kIsWeb) { web_tiles.unregister(key); } else { VectorBasemapLocalTileBridge.unregisterHandler(key); }
      worker?.dispose();
    }

    try {
      final webImage = kIsWeb ? ProjectedWeatherPixels(bytes, bounds) : null;
      if (!kIsWeb) worker = await WeatherFrameTileWorker.open(bytes, bounds);
      if (_disposed || _rasterTickets[groupId] != ticket) {
        release();
        return false;
      }
      var delivered = false;
      int? idleAtDelivery;
      final webCache = <(int, int, int), LocalTileResult>{};
      Future<LocalTileResult?> handle(int z, int x, int y) async {
        LocalTileResult? tile;
        if (webImage != null) {
          final id = (z, x, y);
          if (webCache.length >= 64 && !webCache.containsKey(id)) webCache.remove(webCache.keys.first);
          tile = webCache.putIfAbsent(id, () => (bytes: webImage.tile(z, x, y), contentType: 'image/png'));
        } else {
          tile = await worker!.load(z, x, y);
        }
        if (tile != null) {
          delivered = true;
          if (kIsWeb) idleAtDelivery = _mapIdleGeneration;
        }
        return tile;
      }
      final url = kIsWeb ? web_tiles.register(key, handle) :
          await VectorBasemapLocalTileBridge.registerHandler(key, handle);
      if (url == null || _disposed || _rasterTickets[groupId] != ticket) {
        release();
        return false;
      }
      return await upsertRasterTilesGroup(
        groupId: groupId,
        slot: slot,
        tiles: [url],
        bounds: bounds,
        minZoom: 0,
        maxZoom: (webImage?.maxZoom ?? worker!.maxZoom).toDouble(),
        opacity: opacity,
        resampling: resampling,
        rasterTicket: ticket,
        releaseFrame: release,
        hasTile: kIsWeb ? () => idleAtDelivery != null && _mapIdleGeneration > idleAtDelivery! : () => delivered,
        waitForMapIdle: kIsWeb,
      );
    } catch (e) {
      release();
      debugPrint('Weather projected frame $groupId: $e');
      return false;
    }
  }

  int _mapIdleGeneration = 0;

  /// Web renderer idle event: the camera is still and requested tiles have
  /// completed a render. Native readiness uses its own render-generation gate.
  void notifyRasterMapIdle() => _mapIdleGeneration++;
  int get rasterMapIdleGeneration => _mapIdleGeneration;

  /// Creates or gaplessly swaps an XYZ raster tile overlay
  /// ([ml.RasterSource.tiles] + [ml.RasterStyleLayer]) in [slot].
  Future<bool> upsertRasterTilesGroup({
    required String groupId,
    required VectorBasemapGpuLayerSlot slot,
    required List<String> tiles,
    double minZoom = 0,
    double maxZoom = 22,
    int tileSize = 256,
    double opacity = 1,
    ml.RasterResampling resampling = ml.RasterResampling.linear,
    List<double> bounds = const [-180, -85.051129, 180, 85.051129],
    int? rasterTicket,
    void Function()? releaseFrame,
    bool Function()? hasTile,
    bool waitForMapIdle = false,
  }) {
    final ticket =
        rasterTicket ?? (_rasterTickets[groupId] = ++_nextRasterTicket);
    final complete = Completer<bool>();
    final rev = ++_swapRevision,
        sourceId = 'rq_rst_${groupId}_$rev',
        layerId = 'rq_lyr_${groupId}_$rev';
    final native = native_raster.nativeRasterAccess(style);
    bool current() => !_disposed && _rasterTickets[groupId] == ticket;
    final target = opacity.clamp(0.0, 1.0);
    final layer = ml.RasterStyleLayer(
      id: layerId,
      sourceId: sourceId,
      opacity: ml.Literal(target),
      // raster-fade-duration only governs zoomed tiles. Do not animate this
      // staging handover: the retired source is removed immediately after it.
      opacityTransition: const ml.StyleTransition(duration: Duration.zero),

      rasterResampling: ml.Literal(resampling),
      fadeDuration: const ml.Literal(0),
    );
    final group = _ManagedGpuGroup(
      groupId: groupId,
      sourceId: sourceId,
      slot: slot,
      layers: [layer],
    );
    _serialQueue = _serialQueue.then((_) async {
      if (!current()) {
        releaseFrame?.call();
        complete.complete(false);
        return;
      }
      final previous = _groups[groupId];
      // An actually visible, sub-byte alpha causes native tile requests; zero
      // opacity skips preparation. Never composite the full-opacity pair.
      final staged = previous != null && (native != null || waitForMapIdle);
      if (staged) layer.opacity = const ml.Literal(0.000001);
      if (releaseFrame != null) _rasterReleases[sourceId] = releaseFrame;
      Future<void> discard() async {
        try {
          if (!_disposed) await _disposeGroupInstanceUnlocked(group);
        } finally {
          _rasterReleases.remove(sourceId)?.call();
        }
      }

      try {
        await style.sources.add(
          ml.RasterSource.tiles(
            id: sourceId,
            tiles: tiles,
            bounds: bounds,
            minZoom: minZoom,
            maxZoom: maxZoom,
            tileSize: tileSize,
            volatile: true,
          ),
        );
        if (!current()) {
          await discard();
          complete.complete(false);
          return;
        }
        await style.layers.add(
          layer,
          belowLayerId: previous?.layers.first.id ?? _anchorBelowForSlot(slot),
        );
        if (!current()) {
          await discard();
          complete.complete(false);
          return;
        }
        _slotLayerIds[slot]!.add(layerId);
        if (!staged) {
          _groups[groupId] = group;
          if (previous != null) await _disposeGroupInstanceUnlocked(previous);
          complete.complete(true);
          return;
        }
        // Do not stall the global command queue (gestures and all other
        // overlays continue). A new input or explicit OFF cancels the stage.
        final bounded =
            bounds[0] > -180 ||
            bounds[2] < 180 ||
            bounds[1] > -85 ||
            bounds[3] < 85;
        bool noVisibleTiles() =>
            bounded && (native?.outside(bounds) ?? weatherRasterOutsideWebViewport?.call(bounds) ?? false);
        Future<void> promote() async {
          // Change both opacities in one native command group. No momentary
          // double alpha or empty layer while retiring the old resources.
          style.batch(() {
            for (final old
                in previous.layers.whereType<ml.RasterStyleLayer>()) {
              old.opacity = const ml.Literal(0);
            }
            layer.opacity = ml.Literal(target);
          });
          _groups[groupId] = group;
          await _disposeGroupInstanceUnlocked(previous);
          complete.complete(true);
        }

        // This is inside the serial command dispatch, AFTER style admission.
        // No await from the final projection check until the native batch has
        // been submitted; an old queued camera observation cannot retire data.
        if (current() && noVisibleTiles()) {
          await promote();
          return;
        }
        final start =
            native?.snapshot().generation ?? _mapIdleGeneration;
        unawaited(() async {
          var ready = false;
          try {
            final wait = Stopwatch()..start();
            while (current() && wait.elapsed < const Duration(seconds: 25)) {
              await Future<void>.delayed(const Duration(milliseconds: 65));
              if (!current()) break;
              final status = native?.snapshot();
              final rendered = status != null
                  ? status.loaded && status.generation > start
                  : _mapIdleGeneration > start;
              if (rendered && (hasTile?.call() ?? true)) {
                ready = true;
                break;
              }
            }
          } catch (e) {
            debugPrint('Weather raster $groupId readiness: $e');
          }
          _serialQueue = _serialQueue.then((_) async {
            try {
              // The camera may have exited this bounded frame while the old
              // and new were warming. Recheck here, tied to this exact batch.
              if (!current() || (!ready && !noVisibleTiles())) {
                await discard();
                if (current())
                  debugPrint(
                    'Weather raster $groupId incomplete; prior frame retained',
                  );
                complete.complete(false);
                return;
              }
              await promote();
            } catch (e) {
              debugPrint('Weather raster $groupId handoff: $e');
              if (!complete.isCompleted) complete.complete(false);
            }
          });
        }());
      } catch (e) {
        try {
          await discard();
        } catch (_) {}
        debugPrint('Weather raster $groupId: $e');
        if (!complete.isCompleted) complete.complete(false);
      }
    });
    return complete.future;
  }

  /// Submits paint-only changes for features in an already-mounted GeoJSON
  /// group. The synchronous batch groups paint changes into one native frame.
  /// The public feature-state API still has no per-command completion.
  bool setGroupFeatureStates(
    String groupId,
    Iterable<({int id, Map<String, Object?> state})> changes,
  ) {
    final group = _groups[groupId];
    if (_disposed ||
        _structuralPending.contains(groupId) ||
        group == null ||
        style.sources[group.sourceId] is! ml.GeoJsonSource) {
      return false;
    }
    try {
      final iterator = changes.iterator;
      if (!iterator.moveNext()) return true;
      style.batch(() {
        do {
          final change = iterator.current;
          style.sources.setFeatureState(
            ml.FeatureRef(sourceId: group.sourceId, id: change.id),
            change.state,
          );
        } while (iterator.moveNext());
      });
      return true;
    } catch (error) {
      debugPrint(
        'VectorBasemapGpuOverlayController($groupId) feature state failed: $error',
      );
      return false;
    }
  }

  /// Removes a previously registered source and its layers.
  Future<void> removeGroup(String groupId) {
    _rasterTickets.remove(groupId);
    final pending = _pendingGeoJsonUpdates.remove(groupId);
    if (pending != null && !pending.completer.isCompleted) {
      pending.completer.complete(false);
    }
    _structuralPending.add(groupId);
    final completer = Completer<void>();
    _serialQueue = _serialQueue.then((_) async {
      try {
        if (!_disposed) {
          await _removeGroupUnlocked(groupId);
        }
      } catch (error) {
        // A failed retire is not a successful detach. Keep its registration
        // for a subsequent cleanup attempt or the complete style teardown.
        debugPrint('MapLibre overlay $groupId could not be removed: $error');
      } finally {
        _structuralPending.remove(groupId);
        completer.complete();
      }
    });
    return completer.future;
  }

  /// Returns the lowest active style layer ID belonging to any slot strictly
  /// above [slot], or `null` to append to the top of the style.
  String? _anchorBelowForSlot(VectorBasemapGpuLayerSlot slot) {
    final slots = VectorBasemapGpuLayerSlot.values;
    for (var i = slot.index + 1; i < slots.length; i++) {
      for (final id in _slotLayerIds[slots[i]]!) {
        if (style.layers[id] != null) {
          return id;
        }
      }
    }
    return null;
  }

  Future<void> _removeGroupUnlocked(String groupId) async {
    final existing = _groups[groupId];
    if (existing == null) return;
    await _disposeGroupInstanceUnlocked(existing);
    if (identical(_groups[groupId], existing)) _groups.remove(groupId);
  }

  Future<void> _disposeGroupInstanceUnlocked(_ManagedGpuGroup group) async {
    void forget(String id) {
      for (final ids in _slotLayerIds.values) {
        ids.remove(id);
      }
    }
    if (style.sources[group.sourceId] is ml.GeoJsonSource) {
      await _batchGeoJsonStructure((pending) {
        for (final layer in group.layers.reversed) {
          if (style.layers[layer.id] != null) {
            pending.add(style.layers.remove(layer.id));
          }
        }
        pending.add(style.sources.remove(group.sourceId));
      });
      for (final layer in group.layers) {
        forget(layer.id);
      }
      return;
    }
    for (final layer in group.layers.reversed) {
      if (style.layers[layer.id] != null) {
        await style.layers.remove(layer.id);
      }
      forget(layer.id);
    }
    if (style.sources[group.sourceId] != null) {
      await style.sources.remove(group.sourceId);
    }
    _rasterReleases.remove(group.sourceId)?.call();
  }

  void markDisposed() {
    for (final release in _rasterReleases.values) { release(); }
    _rasterReleases.clear();
    _rasterTickets.clear();
    _disposed = true;
    for (final pending in _pendingGeoJsonUpdates.values) {
      if (!pending.completer.isCompleted) pending.completer.complete(false);
    }
    _pendingGeoJsonUpdates.clear();
    _inFlightGeoJsonUpdates.clear();
    _structuralPending.clear();
    _groups.clear();
    for (final id in _webWindRemovers.keys.toList(growable: false)) {
      _releaseWebWindLayer(id);
    }
    _registeredImages.clear();
    for (final list in _slotLayerIds.values) {
      list.clear();
    }
  }

  /// Formats a Flutter [Color] as an opaque `#rrggbb` CSS hex string for
  /// MapLibre style expressions (opacity is passed separately to match Canvas
  /// `color.withValues(alpha: ...)` semantics).
  static String rgbHex(Color color) {
    final r = (color.r * 255.0).round().clamp(0, 255);
    final g = (color.g * 255.0).round().clamp(0, 255);
    final b = (color.b * 255.0).round().clamp(0, 255);
    final rgb = (r << 16) | (g << 8) | b;
    return '#${rgb.toRadixString(16).padLeft(6, '0')}';
  }
}

class _PendingGeoJsonUpdate {
  const _PendingGeoJsonUpdate({
    required this.data,
    required this.updateExistingLayers,
    required this.completer,
  });

  final ml.GeoJsonData data;
  final void Function(List<ml.StyleLayer> existingLayers)? updateExistingLayers;
  final Completer<bool> completer;
}

class _ManagedGpuGroup {
  const _ManagedGpuGroup({
    required this.groupId,
    required this.sourceId,
    required this.slot,
    required this.layers,
    this.traceLabel,
  });

  final String? traceLabel;
  final String groupId;
  final String sourceId;
  final VectorBasemapGpuLayerSlot slot;
  final List<ml.StyleLayer> layers;
}

class VectorBasemapOverlayBackendScope extends InheritedWidget {
  const VectorBasemapOverlayBackendScope({
    super.key,
    required this.useNativeLayers,
    required super.child,
  });

  final bool useNativeLayers;

  static VectorBasemapOverlayBackendScope? maybeOf(
    BuildContext context,
  ) => context
      .dependOnInheritedWidgetOfExactType<VectorBasemapOverlayBackendScope>();

  @override
  bool updateShouldNotify(VectorBasemapOverlayBackendScope oldWidget) =>
      useNativeLayers != oldWidget.useNativeLayers;
}

/// Exposes the active [VectorBasemapGpuOverlayController] to descendant map
/// layers when GPU MapLibre rendering is active.
class VectorBasemapGpuOverlayScope extends InheritedWidget {
  const VectorBasemapGpuOverlayScope({
    super.key,
    required this.controller,
    this.allowWeatherRasters = true,
    this.allowTyphoon = true,
    this.allowIntensityFills = true,
    this.allowFaults = true,
    this.allowStationDots = true,
    required super.child,
  });

  final VectorBasemapGpuOverlayController controller;
  final bool allowWeatherRasters;
  final bool allowTyphoon;
  final bool allowIntensityFills;
  final bool allowFaults;
  final bool allowStationDots;

  /// True throughout a native map's startup/style rebuild/context recovery,
  /// even if [maybeOf] is currently null. With an isolated test-provided
  /// controller and no owner policy, use that explicitly provided backend.
  static bool useNativeLayersOf(BuildContext context) {
    final decision = VectorBasemapOverlayBackendScope.maybeOf(context);
    if (decision != null) return decision.useNativeLayers;
    return maybeOf(context) != null;
  }

  static VectorBasemapGpuOverlayScope? maybeOf(BuildContext context) {
    if (VectorBasemapOverlayBackendScope.maybeOf(context)?.useNativeLayers == false) {
      return null;
    }
    return context
        .dependOnInheritedWidgetOfExactType<VectorBasemapGpuOverlayScope>();
  }

  @override
  bool updateShouldNotify(VectorBasemapGpuOverlayScope oldWidget) =>
      !identical(controller, oldWidget.controller) ||
      allowWeatherRasters != oldWidget.allowWeatherRasters ||
      allowTyphoon != oldWidget.allowTyphoon ||
      allowIntensityFills != oldWidget.allowIntensityFills ||
      allowFaults != oldWidget.allowFaults ||
      allowStationDots != oldWidget.allowStationDots;
}


/// Rendering ownership for the radar layers while the native style starts.
class VectorBasemapRasterBackendScope extends InheritedWidget {
  const VectorBasemapRasterBackendScope({required this.native, required super.child, super.key});
  final bool native;
  static bool usesNative(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<VectorBasemapRasterBackendScope>()?.native ??
      (VectorBasemapGpuOverlayScope.maybeOf(context)?.allowWeatherRasters ?? false);
  @override
  bool updateShouldNotify(VectorBasemapRasterBackendScope oldWidget) => oldWidget.native != native;
}
