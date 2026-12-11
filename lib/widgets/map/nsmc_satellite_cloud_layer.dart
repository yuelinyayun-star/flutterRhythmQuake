import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:maplibre/maplibre.dart' as ml;

import '../../services/native_nsmc_image.dart';
import '../../services/sources/nsmc_satellite_cloud_service.dart';
import '../../services/sources/source_http_client.dart';
import '../../services/sources/web_source_proxy.dart';
import '../../services/vector_basemap_local_tile_bridge.dart';
import 'gpu_raster_tile_overlay.dart';
import 'nsmc_cloud_tile_provider.dart';
import 'vector_basemap_gpu_overlays.dart';

Uint8List _projectNsmcGpuTile((Uint8List, int, int) input) =>
    NativeNsmcImage.project(input.$1, z: input.$2, y: input.$3);

class NsmcSatelliteCloudLayer extends StatefulWidget {
  const NsmcSatelliteCloudLayer({
    super.key,
    required this.frame,
    this.tileProvider,
  });
  final NsmcSatelliteCloudFrame? frame;
  final NsmcCloudTileProvider? tileProvider;

  @override
  State<NsmcSatelliteCloudLayer> createState() => _NsmcLayerState();
}

class _NsmcLayerState extends State<NsmcSatelliteCloudLayer> {
  static const int _maxGpuTileCache = 64;
  static int _nextGpuImgSeq = 0;

  late final String _gpuImageGroupId = 'nsmc_img_${++_nextGpuImgSeq}';
  final LinkedHashMap<String, Uint8List> _gpuTileCache =
      LinkedHashMap<String, Uint8List>();
  http.Client? _gpuTileClient;
  VectorBasemapGpuOverlayController? _activeGpuController;
  Uint8List? _gpuUploadedImageBytes;
  bool _gpuImageCommitted = false;
  int _gpuImageSyncGen = 0;

  NsmcCloudTileProvider? _provider;
  NsmcTileProviderLease? _lease;
  int? _committed;
  bool _commitScheduled = false;

  void _tryCommit() {
    final data = widget.frame;
    if (!mounted ||
        data == null ||
        !data.isTiled ||
        _provider?.visibleReady(data.time) != true ||
        _commitScheduled) {
      return;
    }
    if (_committed == data.time.millisecondsSinceEpoch) {
      data.onVisibleReady?.call();
      return;
    }
    _commitScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _commitScheduled = false;
      if (!mounted ||
          widget.frame?.time != data.time ||
          _provider?.visibleReady(data.time) != true) {
        return;
      }
      setState(() => _committed = data.time.millisecondsSinceEpoch);
      data.onVisibleReady?.call();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuImageBinding();
  }

  @override
  void didUpdateWidget(covariant NsmcSatelliteCloudLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncGpuImageBinding();
  }

  @override
  void dispose() {
    _gpuImageSyncGen++;
    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(_gpuImageGroupId));
    }
    _gpuTileCache.clear();
    _gpuTileClient?.close();
    _gpuTileClient = null;
    _provider?.dispose();
    super.dispose();
  }

  void _syncGpuImageBinding() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final data = widget.frame;
    final useGpuSingleImage =
        gpuScope != null &&
        gpuScope.allowWeatherRasters &&
        !gpuScope.controller.isDisposed &&
        data != null &&
        !data.isTiled &&
        data.imageBytes.isNotEmpty;
    final controller = useGpuSingleImage ? gpuScope.controller : null;

    if (!identical(controller, _activeGpuController)) {
      final previous = _activeGpuController;
      _activeGpuController = controller;
      _gpuUploadedImageBytes = null;
      _gpuImageSyncGen++;
      _gpuImageCommitted = false;
      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(_gpuImageGroupId));
      }
    }

    if (controller == null || data == null) return;
    if (identical(_gpuUploadedImageBytes, data.imageBytes)) return;

    final bytes = data.imageBytes;
    _gpuUploadedImageBytes = bytes;
    final generation = ++_gpuImageSyncGen;
    const lat = NsmcSatelliteCloudService.mercatorLatitude;
    const quad = ml.LngLatQuad(
      topLeft: ml.Geographic(lon: -180, lat: lat),
      topRight: ml.Geographic(lon: 180, lat: lat),
      bottomRight: ml.Geographic(lon: 180, lat: -lat),
      bottomLeft: ml.Geographic(lon: -180, lat: -lat),
    );
    unawaited(
      controller
          .upsertImageBytesGroup(
            groupId: _gpuImageGroupId,
            slot: VectorBasemapGpuLayerSlot.weatherRaster,
            bytes: bytes,
            coordinates: quad,
            opacity: 0.72,
          )
          .then((ok) {
            if (!mounted ||
                generation != _gpuImageSyncGen ||
                !identical(controller, _activeGpuController)) {
              return;
            }
            if (ok != _gpuImageCommitted) {
              setState(() => _gpuImageCommitted = ok);
            }
          }),
    );
  }

  Future<LocalTileResult?> _fetchProjectedNsmcTile(
    DateTime time,
    int z,
    int x,
    int y,
  ) async {
    final stamp = time.toUtc().millisecondsSinceEpoch;
    final cacheKey = '$stamp/$z/$x/$y';
    final cached = _gpuTileCache.remove(cacheKey);
    if (cached != null) {
      _gpuTileCache[cacheKey] = cached;
      return (bytes: cached, contentType: 'image/png');
    }
    try {
      final client = _gpuTileClient ??= createSourceHttpClient();
      final response = await client
          .get(sourceUri(nsmcSatelliteTileUri(time, z, x, y)))
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200 || response.bodyBytes.isEmpty) {
        return null;
      }
      final projected = await compute(_projectNsmcGpuTile, (
        response.bodyBytes,
        z,
        y,
      ));
      if (projected.isEmpty) return null;
      if (_gpuTileCache.length >= _maxGpuTileCache) {
        _gpuTileCache.remove(_gpuTileCache.keys.first);
      }
      _gpuTileCache[cacheKey] = projected;
      widget.frame?.onVisibleReady?.call();
      return (bytes: projected, contentType: 'image/png');
    } catch (_) {
      return null;
    }
  }

  Widget _buildFlutterTiledLayer(
    BuildContext context,
    NsmcSatelliteCloudFrame data,
    MapCamera camera,
  ) {
    if (!TickerMode.valuesOf(context).enabled) {
      _provider?.dispose();
      _provider = null;
      _lease = null;
      _committed = null;
      return const SizedBox.shrink();
    }
    if (_provider == null || _provider!.isDisposed) {
      _provider = widget.tileProvider ?? NsmcCloudTileProvider();
      _lease = NsmcTileProviderLease(_provider!);
      _committed = null;
    }
    _provider!.targetTime = '${data.time.toUtc().millisecondsSinceEpoch}';
    _provider!.onVisibleReady = _tryCommit;
    _provider!.setView(camera);
    _tryCommit();
    Widget layer(int stamp) => TileLayer(
      key: ValueKey('nsmc-tiles-$stamp'),
      urlTemplate: 'nsmc://$stamp/{z}/{x}/{y}',
      tileProvider: _lease!,
      minNativeZoom: 0,
      maxNativeZoom: 3,
      panBuffer: 1,
      keepBuffer: 1,
      tileDisplay: const TileDisplay.instantaneous(),
      evictErrorTileStrategy: EvictErrorTileStrategy.notVisible,
    );
    final next = data.time.toUtc().millisecondsSinceEpoch;
    return Opacity(
      opacity: 0.72,
      child: Stack(
        children: [
          if (_committed != null) layer(_committed!),
          if (_committed != next) Opacity(opacity: 0, child: layer(next)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final data = widget.frame;
    if (data == null) return const SizedBox.shrink();

    if (data.isTiled) {
      final stamp = data.time.toUtc().millisecondsSinceEpoch;
      return GpuRasterTileOverlay(
        groupId: 'nsmc_satellite_cloud',
        sourceSignature: 'nsmc-tiled-$stamp',
        useWebTileProtocol: true,
        minZoom: 0,
        maxZoom: 3,
        opacity: 0.72,
        localTileHandler: (z, x, y) =>
            _fetchProjectedNsmcTile(data.time, z, x, y),
        fallbackBuilder: (ctx) =>
            _buildFlutterTiledLayer(ctx, data, MapCamera.of(ctx)),
      );
    }

    if ((VectorBasemapGpuOverlayScope.useNativeLayersOf(context) &&
            data.imageBytes.isNotEmpty) ||
        (_gpuImageCommitted &&
            _activeGpuController != null &&
            !_activeGpuController!.isDisposed)) {
      return const SizedBox.shrink();
    }

    final camera = MapCamera.of(context);
    final image = MemoryImage(data.imageBytes);
    return MobileLayerTransformer(
      child: ClipRect(
        child: Stack(
          children: [
            for (final bounds in nsmcSatelliteWorldRects(camera))
              Positioned.fromRect(
                rect: bounds.shift(-camera.pixelOrigin),
                child: Image(
                  image: image,
                  fit: BoxFit.fill,
                  opacity: const AlwaysStoppedAnimation(0.72),
                  gaplessPlayback: true,
                  filterQuality: FilterQuality.medium,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// Repeat the unchanged global image just as the basemap repeats across 180 degrees.
List<Rect> nsmcSatelliteWorldRects(MapCamera camera) {
  final world = Rect.fromPoints(
    camera.projectAtZoom(
      const LatLng(NsmcSatelliteCloudService.mercatorLatitude, -180),
    ),
    camera.projectAtZoom(
      const LatLng(-NsmcSatelliteCloudService.mercatorLatitude, 180),
    ),
  );
  final viewport = camera.pixelBounds;
  final width = camera.getWorldWidthAtZoom();
  if (width <= 0) return world.overlaps(viewport) ? [world] : [];
  final first = ((viewport.left - world.right) / width).floor() + 1;
  final last = ((viewport.right - world.left) / width).ceil() - 1;
  return [
    for (var copy = first; copy <= last; copy++)
      if (world.shift(Offset(copy * width, 0)).overlaps(viewport))
        world.shift(Offset(copy * width, 0)),
  ];
}
