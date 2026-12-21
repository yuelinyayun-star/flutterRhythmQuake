import 'dart:typed_data';

import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native/src/style_controller.dart' show StyleControllerNative;
import 'package:maplibre_native_ffi/maplibre_native_ffi.dart' as ffi;

typedef NativeTileId = ({int z, int x, int y});

bool supportsNativeVectorUpload(ml.StyleController style) =>
    style is StyleControllerNative;

Future<void> updateWorkerEncodedGeoJson(
  ml.StyleController style, String source, String text, Uint8List bytes,
) => (style as StyleControllerNative).updateWorkerEncodedGeoJson(source, text, bytes);

Future<void> addWindVectorSource(
  ml.StyleController style,
  String source,
  void Function(NativeTileId) fetchTile,
  void Function(NativeTileId) cancelTile,
) => (style as StyleControllerNative).addWindVectorSource(
  source,
  ffi.CustomVectorSourceOptions(
    minZoom: 0,
    maxZoom: 22,
    fetchTile: (_, _, tile) => fetchTile((z: tile.z, x: tile.x, y: tile.y)),
    cancelTile: (_, _, tile) => cancelTile((z: tile.z, x: tile.x, y: tile.y)),
  ),
);

void setWindVectorTile(
  ml.StyleController style, String source, NativeTileId tile, Uint8List bytes,
) => (style as StyleControllerNative).setWindVectorTile(source, ffi.CanonicalTileId(z: tile.z, x: tile.x, y: tile.y), bytes);
