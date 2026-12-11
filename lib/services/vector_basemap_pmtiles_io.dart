import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'vector_basemap_pmtiles.dart';

Future<String>? _cachedUrlFuture;

bool isMapLibreVectorBasemapSupported() {
  return Platform.isWindows ||
      Platform.isAndroid ||
      Platform.isIOS ||
      Platform.isMacOS ||
      Platform.isLinux;
}

Future<String> resolveVectorBasemapPmTilesUrl() =>
    _cachedUrlFuture ??= _extractPmTiles().catchError((Object error) {
      _cachedUrlFuture = null;
      throw error;
    });

Future<String> _extractPmTiles() async {
  final baseDir = await _resolveCacheDirectory();
  final tag = kVectorBasemapPmTilesSha256.substring(0, 12);
  final target = File(
    '${baseDir.path}${Platform.pathSeparator}rhythmquake_basemap_$tag.pmtiles',
  );
  if (await target.exists()) {
    final stat = await target.stat();
    if (stat.size == kVectorBasemapPmTilesBytes) {
      return 'pmtiles://${target.uri}';
    }
  }
  final data = await rootBundle.load(kVectorBasemapPmTilesAsset);
  final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  final tmp = File(
    '${target.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
  );
  await tmp.parent.create(recursive: true);
  await tmp.writeAsBytes(bytes, flush: true);
  try {
    if (await target.exists()) {
      await target.delete();
    }
    await tmp.rename(target.path);
  } on FileSystemException {
    // Another isolate or concurrent caller may have moved it into place.
    if (await tmp.exists()) {
      await tmp.delete();
    }
    if (!await target.exists()) rethrow;
  }
  return 'pmtiles://${target.uri}';
}

Future<Directory> _resolveCacheDirectory() async {
  try {
    return await getTemporaryDirectory();
  } catch (_) {
    return Directory.systemTemp;
  }
}
