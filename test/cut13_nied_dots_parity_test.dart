import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:flutterrhythmquake/widgets/map/station_dot_painter_layer.dart';
void main() {
 for (final zoom in [false, true]) {
  test('packed worker exact GeoJSON parity sizing=$zoom', () async {
   final dots = List.generate(1725, (i) => StationDot(
    coordinate: LatLng((i%180)-90.0, (i%360)-180.0),
    color: Color.fromARGB(i%256, i%11, i%239, i%255), radius: (i%17)/3.0,
    fillOpacity: (i%9-1)/5.0, borderOpacity: (i%7-1)/5.0, borderWidth: (i%5-1)/2.0));
   final expected=jsonEncode(stationDotsReferenceGeoJson(dots,zoom));
   final actual=await compute(encodeNiedDisplayDots,packNiedDisplayDots(dots,zoom));
   expect(actual,expected);
   expect(encodeNiedDisplayDots(packNiedDisplayDots([],zoom)),jsonEncode(stationDotsReferenceGeoJson([],zoom)));
  });
 }
}
