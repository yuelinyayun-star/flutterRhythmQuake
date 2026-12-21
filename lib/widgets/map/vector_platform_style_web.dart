import 'dart:typed_data';

import 'package:maplibre/maplibre.dart' as ml;

typedef NativeTileId = ({int z, int x, int y});

bool supportsNativeVectorUpload(ml.StyleController style) => false;

Never _unsupported() => throw UnsupportedError('Native vector tile upload');

Future<void> updateWorkerEncodedGeoJson(
  ml.StyleController style, String source, String text, Uint8List bytes,
) async => _unsupported();

Future<void> addWindVectorSource(
  ml.StyleController style, String source,
  void Function(NativeTileId) fetchTile, void Function(NativeTileId) cancelTile,
) async => _unsupported();

void setWindVectorTile(
  ml.StyleController style, String source, NativeTileId tile, Uint8List bytes,
) => _unsupported();
