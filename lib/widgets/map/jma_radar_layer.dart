import 'dart:ui' as ui;

import '../../services/background_service.dart';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../../services/sources/jma_radar_service.dart';
import 'gpu_raster_tile_overlay.dart';
import '../../services/vector_basemap_local_tile_bridge.dart';
import 'weather_raster_pixels.dart';

class JmaRadarLayer extends StatelessWidget {
  const JmaRadarLayer({
    super.key,
    required this.frame,
    required this.tileProvider,
    required this.reset,
    required this.errorTileCallback,
    this.tileLoader,
  });

  // A fixture may supply original archived official even-zoom tiles here;
  // normal operation always uses the configured JMA backend below.
  final LocalTileHandler? tileLoader;
  final JmaRadarFrame? frame;
  final TileProvider tileProvider;
  final Stream<void> reset;
  final ErrorTileCallBack errorTileCallback;

  @override
  Widget build(BuildContext context) {
    final data = frame;
    if (data == null) return const SizedBox.shrink();
    final urlTemplate = data.tileUrlTemplate;
    return GpuRasterTileOverlay(
      groupId: 'jma_radar',
      sourceSignature: '${data.basetime}|${data.validtime}',
      minZoom: 4,
      maxZoom: 10,
      useWebTileProtocol: true,
      opacity: 0.58,
      localTileHandler: (z, x, y) => jmaRadarDisplayTile(
        z,
        x,
        y,
        tileLoader ??
            (z, x, y) async {
              final service = JmaRadarService();
              final url = urlTemplate
                  .replaceAll('{z}', '$z')
                  .replaceAll('{x}', '$x')
                  .replaceAll('{y}', '$y');
              // A hosted foreground engine has no polling owner. Fetch this exact
              // official tile through createSourceHttpClient (Android Rust HTTP);
              // never start a duplicate catalog poll or retry via another backend.
              if (service.usesNativeBackend &&
                  !BackgroundService()
                      .isAndroidConnectionHostedByForegroundService) {
                final bytes = await service.loadNativeTile(
                  Uri.parse(url),
                  Future<void>.delayed(const Duration(seconds: 15)),
                );
                if (bytes == null || bytes.isEmpty) return null;
                return (bytes: bytes, contentType: 'image/png');
              }
              return WeatherTileHttpFetcher.fetchTemplate(
                urlTemplate,
                z,
                x,
                y,
                headers: const {'Referer': 'https://www.jma.go.jp/bosai/nowc/'},
                sendBrowserSafeHeaders: true,
                defaultContentType: 'image/png',
              );
            },
      ),
      fallbackBuilder: (_) => Opacity(
        opacity: 0.58,
        child: TileLayer(
          key: ValueKey('jma-radar-${data.basetime}-${data.validtime}'),
          urlTemplate: urlTemplate,
          userAgentPackageName: 'flutterrhythmquake/1.0',
          tileProvider: tileProvider,
          minNativeZoom: 4,
          maxNativeZoom: 10,
          nativeZoomStep: 2,
          retainPreviousZoomOnError: true,
          tileBuilder: (_, child, tile) {
            final image = tile.loadError ? null : tile.imageInfo?.image;
            return image == null
                ? child
                : CustomPaint(painter: _JmaRadarCpuTilePainter(image));
          },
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

/// Radar tiles are translucent. Replace the parent/child pixels in this
/// radar-only opacity layer (including transparent pixels), rather than
/// blending both zoom levels where a new tile has already arrived.
class _JmaRadarCpuTilePainter extends CustomPainter {
  const _JmaRadarCpuTilePainter(this.image);
  final ui.Image image;

  @override
  void paint(Canvas canvas, Size size) => paintImage(
    canvas: canvas,
    rect: Offset.zero & size,
    image: image,
    fit: BoxFit.fill,
    blendMode: BlendMode.src,
  );

  @override
  bool shouldRepaint(covariant _JmaRadarCpuTilePainter oldDelegate) =>
      oldDelegate.image != image;
}
