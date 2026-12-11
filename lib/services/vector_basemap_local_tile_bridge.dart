import 'dart:typed_data';

import 'vector_basemap_local_tile_bridge_web.dart'
    if (dart.library.io) 'vector_basemap_local_tile_bridge_io.dart'
    as platform;

typedef LocalTileResult = ({Uint8List bytes, String contentType});
typedef LocalTileHandler =
    Future<LocalTileResult?> Function(int z, int x, int y);

/// Loopback-only HTTP bridge on native platforms that lets MapLibre Native's
/// GPU `RasterSource.tiles` consume tiles fetched/processed by Rust or custom
/// Dart providers (`NativeJmaTileOwner`, `NativeNsmcImage`, `source_http_client`)
/// without bypassing TLS, proxy, or Rust backend logic.
///
/// On Web, returns `false`/`null` so callers pass direct/same-origin URLs.
abstract final class VectorBasemapLocalTileBridge {
  static bool get supported => platform.isLocalTileBridgeSupported;

  static Future<String?> registerHandler(
    String key,
    LocalTileHandler handler,
  ) => platform.registerLocalTileHandler(key, handler);

  static void unregisterHandler(String key) =>
      platform.unregisterLocalTileHandler(key);
}
