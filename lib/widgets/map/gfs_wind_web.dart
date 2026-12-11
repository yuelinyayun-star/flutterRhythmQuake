import 'dart:typed_data';

import 'vector_basemap_gpu_overlays.dart';

/// Browser builds keep their existing wind painter. The app never creates
/// this native renderer on a platform without the native vector-tile API.
class GfsWindNativeRenderer {
  GfsWindNativeRenderer(
    this.controller,
    String id, {
    double pixelRatio = 1,
  });
  final VectorBasemapGpuOverlayController controller;
  bool get canSubmit => false;
  Future<void> start() async => throw UnsupportedError('Native wind rendering');
  void setPixelRatio(double value) {}
  void setVisible(bool value) {}
  void submit(Float64List segments) => throw UnsupportedError('Native wind rendering');
  void dispose() {}
}
