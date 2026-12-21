import 'dart:typed_data';

import 'package:flutter_map/flutter_map.dart';

import 'gfs_wind_native.dart';
export 'gfs_wind_native.dart' show GfsWindNativeRenderer;

void submitWindDisplayFrame(
  GfsWindNativeRenderer renderer,
  Float64List frame,
  MapCamera camera,
) => renderer.submit(frame);
