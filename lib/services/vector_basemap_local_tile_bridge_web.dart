import 'vector_basemap_local_tile_bridge.dart';

bool get isLocalTileBridgeSupported => false;

Future<String?> registerLocalTileHandler(
  String key,
  LocalTileHandler handler,
) async => null;

void unregisterLocalTileHandler(String key) {}
