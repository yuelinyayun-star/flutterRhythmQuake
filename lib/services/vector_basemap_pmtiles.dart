import 'dart:convert';

import 'package:flutter_map/flutter_map.dart' show MapCamera;
import 'package:maplibre/maplibre.dart' show CameraPosition, Geographic;

import 'vector_basemap_pmtiles_web.dart'
    if (dart.library.io) 'vector_basemap_pmtiles_io.dart'
    as platform;

const String kVectorBasemapPmTilesAsset = 'assets/maps/ka/basemap.pmtiles';
const String kVectorBasemapPmTilesSha256 =
    '22be7aca338a8640e47b2d0c79bf03d70a163a94ba0db9a5a454322fd7ec01d2';
const int kVectorBasemapPmTilesBytes = 3732099;

/// Resolves the `pmtiles://` source URL for the bundled KA vector basemap.
///
/// On native platforms, the asset is extracted once to a versioned cache file
/// and reused across rebuilds and restarts. On Web, it resolves directly to
/// the hosted Flutter asset URL (requiring HTTP Range support).
Future<String> resolveVectorBasemapPmTilesUrl() =>
    platform.resolveVectorBasemapPmTilesUrl();

/// Fast synchronous check for whether the current platform/runtime can use
/// GPU MapLibre rendering.
bool isMapLibreVectorBasemapSupported() =>
    platform.isMapLibreVectorBasemapSupported();

/// Builds the MapLibre Style v8 JSON for the bundled KA PMTiles basemap.
///
/// Preserves the exact three-dataset composition order (global -> Japan ->
/// China), ocean `#202124`, land `#393939`, and 1 px `#bbbbbb` rounded strokes.
String buildVectorBasemapStyleJson(String pmtilesSourceUrl) {
  return jsonEncode({
    'version': 8,
    'sources': {
      'basemap': {'type': 'vector', 'url': pmtilesSourceUrl},
    },
    'layers': [
      {
        'id': 'ocean',
        'type': 'background',
        'paint': {'background-color': '#202124'},
      },
      for (var index = 0; index < 3; index++) ...[
        {
          'id': 'dataset${index}_fill',
          'type': 'fill',
          'source': 'basemap',
          'source-layer': 'dataset${index}_fill',
          'paint': {'fill-color': '#393939'},
        },
        {
          'id': 'dataset${index}_border',
          'type': 'line',
          'source': 'basemap',
          'source-layer': 'dataset${index}_border',
          'layout': {'line-cap': 'round', 'line-join': 'round'},
          'paint': {'line-color': '#bbbbbb', 'line-width': 1},
        },
      ],
    ],
  });
}

/// Converts a `flutter_map` 256 px-world [MapCamera] to a MapLibre 512 px-world
/// [CameraPosition].
CameraPosition mapLibreCameraFromFlutterMap(MapCamera camera) {
  final rawLat = camera.center.latitude;
  final rawLon = camera.center.longitude;
  final rawZoom = camera.zoom;
  final rawRot = camera.rotation;
  final lat = rawLat.isFinite ? rawLat.clamp(-85.05112878, 85.05112878) : 0.0;
  final lon = rawLon.isFinite ? rawLon : 0.0;
  final zoom = rawZoom.isFinite ? (rawZoom - 1.0).clamp(0.0, 22.0) : 3.0;
  final bearing = rawRot.isFinite ? -rawRot : 0.0;
  return CameraPosition(
    center: Geographic(lon: lon, lat: lat),
    zoom: zoom,
    bearing: bearing,
    pitch: 0,
  );
}
