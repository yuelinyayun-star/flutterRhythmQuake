import 'weather_native_abi_guard.dart';
import 'global_temperature_tile_projection.dart';
export 'global_temperature_tile_projection.dart' show GlobalTemperatureTilePlan;
import 'package:intl/intl.dart';

import 'native_global_temperature_tile_stub.dart'
    if (dart.library.io) 'native_global_temperature_tile_io.dart'
    as native;

final _periodFormat = DateFormat('yyyyMMddHH', 'en_US');

GlobalTemperatureTilePlan globalTemperatureTilePlan(DateTime time) {
  if (native.selected) {
    final plan = native.plan(time.microsecondsSinceEpoch);
    return (
      period: plan[0] as String,
      urlTemplate: plan[1] as String,
      delay: Duration(microseconds: plan[2] as int),
    );
  }
  final now = time.toUtc();
  final period = _periodFormat.format(now);
  final nextHour = DateTime.utc(now.year, now.month, now.day, now.hour + 1);
  return (
    period: period,
    urlTemplate:
        'https://weathermaps.weatherapi.com/tmp2m/tiles/$period/{z}/{x}/{y}.png',
    delay: nextHour.difference(now),
  );
}

GlobalTemperatureTilePlan? availableGlobalTemperatureTilePlan(DateTime time) {
  GlobalTemperatureTilePlan? result;
  if (!weatherNativeAbiReady('Global temperature tiles', () {
    result = globalTemperatureTilePlan(time);
  })) return null;
  return result;
}
