import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'vector_basemap_pmtiles.dart';

bool? _webGlSupportedCache;

bool isMapLibreVectorBasemapSupported() {
  final cached = _webGlSupportedCache;
  if (cached != null) return cached;
  try {
    final doc = globalContext['document'] as JSObject?;
    if (doc == null) return _webGlSupportedCache = false;
    final canvas =
        doc.callMethod<JSObject?>('createElement'.toJS, 'canvas'.toJS);
    if (canvas == null) return _webGlSupportedCache = false;
    final gl2 = canvas.callMethod<JSAny?>('getContext'.toJS, 'webgl2'.toJS);
    if (gl2 != null) return _webGlSupportedCache = true;
    final gl = canvas.callMethod<JSAny?>('getContext'.toJS, 'webgl'.toJS);
    return _webGlSupportedCache = gl != null;
  } catch (_) {
    return _webGlSupportedCache = false;
  }
}

Future<String> resolveVectorBasemapPmTilesUrl() async {
  final url = Uri.base.resolve('assets/$kVectorBasemapPmTilesAsset');
  return 'pmtiles://$url';
}
