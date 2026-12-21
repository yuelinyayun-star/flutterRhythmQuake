import '../../services/background_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../../services/sources/jma_satellite_cloud_service.dart';
import 'gpu_raster_tile_overlay.dart';

class JmaSatelliteCloudLayer extends StatelessWidget {
  const JmaSatelliteCloudLayer({
    super.key,
    required this.frame,
    required this.tileProvider,
    required this.reset,
    required this.errorTileCallback,
  });

  final JmaSatelliteCloudFrame? frame;
  final TileProvider tileProvider;
  final Stream<void> reset;
  final ErrorTileCallBack errorTileCallback;

  @override
  Widget build(BuildContext context) {
    final data = frame;
    if (data == null) return const SizedBox.shrink();
    final urlTemplate = data.tileUrlTemplate;
    return GpuRasterTileOverlay(
      groupId: 'jma_satellite_cloud',
      sourceSignature: '${data.basetime}|${data.validtime}',
      // JMA's full-disk B13/TBB product supplies XYZ zooms 3 through 5.
      minZoom: 3,
      maxZoom: 5,
      opacity: 0.60,
      directUrlTemplate: urlTemplate,
      localTileHandler: (z, x, y) async {
        final service = JmaSatelliteCloudService();
        final url = urlTemplate
            .replaceAll('{z}', '$z')
            .replaceAll('{x}', '$x')
            .replaceAll('{y}', '$y');
        // A hosted foreground engine has no polling owner. Fetch this exact
              // official tile through createSourceHttpClient (Android Rust HTTP);
              // never start a duplicate catalog poll or retry via another backend.
              if (service.usesNativeBackend && !BackgroundService().isAndroidConnectionHostedByForegroundService) {
          final bytes = await service.loadNativeTile(
            Uri.parse(url),
            Future<void>.delayed(const Duration(seconds: 15)),
          );
          if (bytes == null || bytes.isEmpty) return null;
          return (bytes: bytes, contentType: 'image/jpeg');
        }
        return WeatherTileHttpFetcher.fetchTemplate(
          urlTemplate,
          z,
          x,
          y,
          defaultContentType: 'image/jpeg',
        );
      },
      fallbackBuilder: (_) => Opacity(
        opacity: 0.6,
        child: TileLayer(
          key: ValueKey('jma-satellite-${data.basetime}-${data.validtime}'),
          urlTemplate: urlTemplate,
          userAgentPackageName: 'flutterrhythmquake/1.0',
          tileProvider: tileProvider,
          minNativeZoom: 3,
          maxNativeZoom: 5,
          panBuffer: 1,
          keepBuffer: 3,
          evictErrorTileStrategy: EvictErrorTileStrategy.notVisible,
          reset: reset,
          errorTileCallback: errorTileCallback,
          tileDisplay: const TileDisplay.instantaneous(),
        ),
      ),
    );
  }
}
