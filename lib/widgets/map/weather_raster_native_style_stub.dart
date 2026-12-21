import 'package:maplibre/maplibre.dart' as ml;
typedef NativeRasterAccess = ({
  ({bool loaded, int generation}) Function() snapshot,
  bool Function(List<double>) outside,
});

NativeRasterAccess? nativeRasterAccess(ml.StyleController style) => null;

Future<void> moveWeatherCamera(ml.MapController map, ml.CameraUpdate update) =>
    map.moveCamera(update);
