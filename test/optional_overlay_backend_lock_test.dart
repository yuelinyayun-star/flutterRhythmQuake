import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/gpu_raster_tile_overlay.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

void main() {
  testWidgets('eligible raster never mounts CPU while GPU has no controller', (
    tester,
  ) async {
    final overlay = GpuRasterTileOverlay(
      groupId: 'test-raster',
      sourceSignature: 'test',
      opacity: 1,
      directUrlTemplate: 'https://example.com/{z}/{x}/{y}.png',
      fallbackBuilder: (_) => const SizedBox(key: Key('raster-fallback')),
    );
    Future<void> mount(bool gpu, Widget child) => tester.pumpWidget(
      VectorBasemapOverlayBackendScope(useNativeLayers: gpu, child: child),
    );
    await mount(true, overlay);
    expect(find.byKey(const Key('raster-fallback')), findsNothing);
    await mount(false, overlay);
    expect(find.byKey(const Key('raster-fallback')), findsOneWidget);
    await mount(
      true,
      GpuRasterTileOverlay(
        groupId: 'test-raster',
        sourceSignature: 'unsupported',
        opacity: 1,
        fallbackBuilder: (_) => const SizedBox(key: Key('raster-fallback')),
      ),
    );
    expect(find.byKey(const Key('raster-fallback')), findsOneWidget);
  });
}
