import 'package:maplibre/maplibre.dart' as ml;
import 'package:maplibre_native/weather_raster_readiness.dart';
import 'weather_raster_native_style_stub.dart' show NativeRasterAccess;

NativeRasterAccess? nativeRasterAccess(ml.StyleController style) {
  if (style is! StyleControllerNative) return null;
  return (snapshot: () => style.weatherRasterReadiness, outside: style.weatherRasterOutsideViewport);
}
