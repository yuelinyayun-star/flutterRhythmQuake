import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:maplibre_web/maplibre_web.dart' show StyleControllerWeb;

import 'vector_basemap_gpu_overlays.dart';

@JS('document.baseURI')
external String get _documentBase;

extension type _WindModule(JSObject _) implements JSObject {
  external _WindHandle createWind(JSObject map, String id);
}

extension type _WindHandle(JSObject _) implements JSObject {
  external void mount(String? below);
  external void visible(bool value);
  external void submit(JSFloat64Array segments, double sourceCenter);
  external void remove();
}

class GfsWindNativeRenderer {
  GfsWindNativeRenderer(this.controller, this.id, {double pixelRatio = 1});
  final VectorBasemapGpuOverlayController controller;
  final String id;
  static Future<_WindModule>? _module;
  _WindHandle? _handle;
  bool _mounted = false, _disposed = false, _visible = false;

  bool get canSubmit => _mounted && !_disposed && _visible;
  Future<void> start() async {
    try {
      final style = controller.style;
      if (style is! StyleControllerWeb || style.customLayerMap == null) {
        throw StateError('Expected the active MapLibre GL JS style for wind');
      }
      final module = await (_module ??=
          importModule(
            Uri.parse(_documentBase).resolve('gfs_wind.mjs').toString().toJS,
          ).toDart.then(_WindModule.new).catchError((Object error) {
            _module = null;
            throw error;
          }));
      if (_disposed || controller.isDisposed || style.customLayerMap == null) {
        return;
      }
      final handle = module.createWind(style.customLayerMap!, id);
      _handle = handle;
      _mounted = await controller.mountWebWindLayer(
        layerId: id,
        addLayer: (below) => handle.mount(below),
        removeLayer: () => handle.remove(),
      );
      if (!_disposed && _mounted) handle.visible(_visible);
    } catch (e, stack) {
      if (!_disposed) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: e,
            stack: stack,
            library: 'RhythmQuake wind',
          ),
        );
      }
    }
  }

  void setPixelRatio(double value) {} // live WebGL canvas backing-store scale
  void setVisible(bool value) {
    _visible = value;
    _handle?.visible(value);
  }

  void submit(Float64List segments, double sourceCenter) {
    if (canSubmit) _handle?.submit(segments.toJS, sourceCenter);
  }

  void dispose() {
    _disposed = true;
    _mounted = false;
    if (!controller.isDisposed) controller.removeWebWindLayer(id);
  }
}

/// Pass the actual solver viewport, not a representative particle. At wide
/// zoom levels particles may occupy multiple worlds; their positions are not
/// a reliable estimate of the camera's world copy.
void submitWindDisplayFrame(
  GfsWindNativeRenderer renderer,
  Float64List frame,
  MapCamera camera,
) {
  final width = camera.getWorldWidthAtZoom(camera.zoom);
  if (width > 0)
    renderer.submit(
      frame,
      (camera.pixelOrigin.dx + camera.size.width / 2) / width,
    );
}
