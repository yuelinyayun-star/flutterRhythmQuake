import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import '../../services/sources/source_http_client.dart';
import '../../services/vector_basemap_local_tile_bridge.dart';
import 'vector_basemap_gpu_overlays.dart';
import 'weather_web_tile_protocol_stub.dart'
    if (dart.library.js_interop) 'weather_web_tile_protocol.dart'
    as web_tiles;

/// Renders an XYZ raster tile overlay natively inside MapLibre GPU's
/// `weatherRaster` slot when GPU vector basemap rendering is active, and
/// transparently falls back to [fallbackBuilder] in no-GPU CPU mode, online
/// raster tile basemaps, and widget tests.
class GpuRasterTileOverlay extends StatefulWidget {
  const GpuRasterTileOverlay({
    super.key,
    required this.groupId,
    required this.sourceSignature,
    required this.opacity,
    required this.fallbackBuilder,
    this.slot = VectorBasemapGpuLayerSlot.weatherRaster,
    this.minZoom = 0,
    this.maxZoom = 18,
    this.directUrlTemplate,
    this.localTileHandler,
    this.useWebTileProtocol = false,
  });

  final String groupId;
  final VectorBasemapGpuLayerSlot slot;
  final String sourceSignature;
  final double minZoom;
  final double maxZoom;
  final double opacity;
  final String? directUrlTemplate;
  final LocalTileHandler? localTileHandler;
  final bool useWebTileProtocol;
  final WidgetBuilder fallbackBuilder;

  @override
  State<GpuRasterTileOverlay> createState() => _GpuRasterTileOverlayState();
}

class _GpuRasterTileOverlayState extends State<GpuRasterTileOverlay> {
  static int _nextHandlerSeq = 0;

  late final String _handlerKey = '${widget.groupId}_${++_nextHandlerSeq}';
  VectorBasemapGpuOverlayController? _activeGpuController;
  String? _uploadedSignature;
  bool _reportedMissingTransport = false;

  int _syncGeneration = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncGpuBinding();
  }

  @override
  void didUpdateWidget(covariant GpuRasterTileOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncGpuBinding();
  }

  @override
  void dispose() {
    _syncGeneration++;

    final controller = _activeGpuController;
    _activeGpuController = null;
    if (controller != null && !controller.isDisposed) {
      unawaited(controller.removeGroup(widget.groupId));
    }
    super.dispose();
  }

  void _syncGpuBinding() {
    final gpuScope = VectorBasemapGpuOverlayScope.maybeOf(context);
    final controller =
        gpuScope != null &&
            gpuScope.allowWeatherRasters &&
            !gpuScope.controller.isDisposed
        ? gpuScope.controller
        : null;

    if (!identical(controller, _activeGpuController)) {
      final previous = _activeGpuController;
      _activeGpuController = controller;
      _uploadedSignature = null;
      _syncGeneration++;
      _reportedMissingTransport = false;

      if (previous != null && !previous.isDisposed) {
        unawaited(previous.removeGroup(widget.groupId));
      }
    }

    if (controller == null) return;

    final useLocalBridge =
        VectorBasemapLocalTileBridge.supported &&
        widget.localTileHandler != null;
    final useWebProtocol =
        kIsWeb && widget.useWebTileProtocol && widget.localTileHandler != null;
    if (!useLocalBridge &&
        !useWebProtocol &&
        (widget.directUrlTemplate == null ||
            widget.directUrlTemplate!.isEmpty)) {
      if (!_reportedMissingTransport) {
        _reportedMissingTransport = true;
        _syncGeneration++;
        _uploadedSignature = null;
        unawaited(controller.removeGroup(widget.groupId));
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: StateError(
              'No native tile transport for ${widget.groupId}',
            ),
            library: 'RhythmQuake map',
          ),
        );
      }
      return;
    }

    _reportedMissingTransport = false;
    if (_uploadedSignature == widget.sourceSignature) return;
    _uploadedSignature = widget.sourceSignature;
    final generation = ++_syncGeneration;
    final minZoom = widget.minZoom;
    final maxZoom = widget.maxZoom;
    final opacity = widget.opacity;
    final handler = widget.localTileHandler;
    final directUrl = widget.directUrlTemplate;

    unawaited(() async {
      String? tileUrl;
      final frameKey = '${_handlerKey}_$generation';
      var delivered = false;
      int? idleAtDelivery;
      void retire() {
        if (useLocalBridge)
          VectorBasemapLocalTileBridge.unregisterHandler(frameKey);
        if (useWebProtocol) web_tiles.unregister(frameKey);
      }

      if ((useLocalBridge || useWebProtocol) && handler != null) {
        Future<LocalTileResult?> handle(int z, int x, int y) async {
          final tile = await handler(z, x, y);
          if (tile != null && tile.bytes.isNotEmpty) {
            delivered = true;
            if (useWebProtocol) {
              idleAtDelivery = controller.rasterMapIdleGeneration;
            }
          }
          return tile;
        }

        try {
          tileUrl = useLocalBridge
              ? await VectorBasemapLocalTileBridge.registerHandler(
                  frameKey,
                  handle,
                )
              : web_tiles.register(frameKey, handle);
        } catch (error) {
          retire();
          debugPrint('Weather tile protocol ${widget.groupId}: $error');
          return;
        }
      } else {
        tileUrl = directUrl;
      }
      if (!mounted ||
          generation != _syncGeneration ||
          !identical(controller, _activeGpuController) ||
          tileUrl == null ||
          tileUrl.isEmpty) {
        retire();
        return;
      }
      await controller.upsertRasterTilesGroup(
        groupId: widget.groupId,
        slot: widget.slot,
        tiles: [tileUrl],
        minZoom: minZoom,
        maxZoom: maxZoom,
        tileSize: 256,
        opacity: opacity,
        releaseFrame: retire,
        hasTile: useWebProtocol
            ? () =>
                  idleAtDelivery != null &&
                  controller.rasterMapIdleGeneration > idleAtDelivery!
            : (useLocalBridge ? () => delivered : null),
        waitForMapIdle: useWebProtocol,
      );
    }());
  }

  @override
  Widget build(BuildContext context) {
    // The map owns the rendering backend. A pending style or unavailable
    // transport cannot transfer a single layer to Flutter.
    if (VectorBasemapRasterBackendScope.usesNative(context) ||
        VectorBasemapGpuOverlayScope.useNativeLayersOf(context)) {
      return const SizedBox.shrink();
    }
    return widget.fallbackBuilder(context);
  }
}

/// Shared HTTP client helper for fetching standard XYZ weather tiles through
/// the app's configured TLS/proxy client (`createSourceHttpClient`).
class WeatherTileHttpFetcher {
  WeatherTileHttpFetcher._();
  static http.Client? _client;

  static http.Client get _sharedClient => _client ??= createSourceHttpClient();

  static Future<LocalTileResult?> fetchTemplate(
    String urlTemplate,
    int z,
    int x,
    int y, {
    Map<String, String>? headers,
    String defaultContentType = 'image/png',
    bool sendBrowserSafeHeaders = false,
  }) async {
    final url = urlTemplate
        .replaceAll('{z}', '$z')
        .replaceAll('{x}', '$x')
        .replaceAll('{y}', '$y');
    try {
      final response = await _sharedClient
          .get(
            Uri.parse(url),
            headers: (sendBrowserSafeHeaders && kIsWeb)
                ? null
                : {'User-Agent': 'flutterrhythmquake/1.0', ...?headers},
          )
          .timeout(const Duration(seconds: 12));
      if (response.statusCode != 200 || response.bodyBytes.isEmpty) {
        return null;
      }
      final ct = response.headers['content-type'] ?? defaultContentType;
      return (bytes: response.bodyBytes, contentType: ct);
    } catch (_) {
      return null;
    }
  }
}
