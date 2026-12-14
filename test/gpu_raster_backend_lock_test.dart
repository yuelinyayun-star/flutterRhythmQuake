import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/map/gpu_raster_tile_overlay.dart';
import 'package:flutterrhythmquake/widgets/map/vector_basemap_gpu_overlays.dart';

void main() {
  testWidgets('a locked GPU map never paints Flutter rasters while unbound', (
    tester,
  ) async {
    final result = <String>[];
    Widget overlay() => GpuRasterTileOverlay(
      groupId: 'weather',
      sourceSignature: '20261212',
      opacity: 0.6,
      fallbackBuilder: (_) {
        result.add('CPU');
        return const SizedBox();
      },
    );
    await tester.pumpWidget(
      VectorBasemapRasterBackendScope(native: true, child: overlay()),
    );
    await tester.pumpWidget(
      VectorBasemapOverlayBackendScope(useNativeLayers: true, child: overlay()),
    );
    expect(result, isEmpty);
    await tester.pumpWidget(
      VectorBasemapOverlayBackendScope(
        useNativeLayers: false,
        child: overlay(),
      ),
    );
    expect(result, ['CPU']);
  });
}
