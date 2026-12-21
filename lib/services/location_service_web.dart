import 'dart:js_interop';
import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier;
import 'package:geolocator/geolocator.dart' show Position;
import 'location_public.dart';
export 'location_public.dart';

@JS('__rqBrowserLocation')
external _Location? get _installed;
extension type _Location(JSObject _) implements JSObject {
  external _View projection();
  external JSPromise<JSObject?> requestCurrent(JSFunction deliver);
  external void manual(double lat,double lon,JSFunction deliver);
  external void setNative(JSArray<JSNumber> values,int flags,String floor,int micros);
}
extension type _View(JSObject _) implements JSObject {
  external String get status;
  external String get source;
  external JSArray<JSNumber>? get row;
  external JSArray<JSNumber> get extra;
  external int get flags;
  external String get floorText;
  external int get micros;
}
class LocationService {
  static final _instance=LocationService._();
  factory LocationService()=>_instance;
  LocationService._();
  _Location get _bridge=>_installed??(throw UnsupportedError('Rust/Wasm browser location unavailable'));
  final _position=ValueNotifier<Position?>(null), _status=ValueNotifier(LocationServiceStatus.idle), _source=ValueNotifier(LocationSource.unknown);
  // Preserve the public identity of an explicitly supplied Position even when ValueNotifier
  // deduplicates equal objects. This is presentation only: Rust decides source, status and retention.
  Position? _lastPresentation;
  Position? get currentPosition=>_lastPresentation;
  LocationSource get currentSource=>_installed==null?LocationSource.unknown:LocationSource.values.byName(_bridge.projection().source);
  String? get ipRegion=>null;
  String? get resolvedAdminArea=>null;
  String? get bestRegionLabel=>null;
  ValueListenable<Position?> get positionListenable=>_position;
  ValueListenable<LocationServiceStatus> get statusListenable=>_status;
  ValueListenable<LocationSource> get sourceListenable=>_source;
  Future<void> init() async { await requestCurrentPosition(); }
  Future<Position?> requestCurrentPosition() async {
    Position? delivered;
    final p=await _bridge.requestCurrent(((JSObject _) {
      final view=_bridge.projection();
      if(view.status=='available'){delivered=_positionFrom(view);}
      _publish(view,delivered);
    }).toJS).toDart;
    return p==null?null:delivered;
  }
  void setCurrentLatLng(double latitude,double longitude) {
    _bridge.manual(latitude,longitude,((JSObject _) {
      final view=_bridge.projection();_publish(view,_positionFrom(view));
    }).toJS);
  }
  void setCurrentPosition(Position p){
    final fields=[p.latitude,p.longitude,p.timestamp.millisecondsSinceEpoch.toDouble(),p.altitude,p.altitudeAccuracy,p.accuracy,p.heading,p.speed,p.headingAccuracy,p.speedAccuracy,p.verticalSpeed,p.verticalSpeedAccuracy];
    int flags=0;final attrs=[p.floor!=null,p.isMocked,p.timestamp.isUtc,p.hasAccuracy,p.hasAltitude,p.hasAltitudeAccuracy,p.hasHeading,p.hasHeadingAccuracy,p.hasSpeed,p.hasSpeedAccuracy,p.hasVerticalSpeed,p.hasVerticalSpeedAccuracy];
    for(var i=0;i<attrs.length;i++){if(attrs[i])flags|=1<<i;}
    _bridge.setNative(fields.map((v)=>v.toJS).toList().toJS,flags,(p.floor??0).toString(),
         p.timestamp.microsecondsSinceEpoch-p.timestamp.millisecondsSinceEpoch*1000);
    _publish(_bridge.projection(),p);
  }
  void _publish(_View view,Position? value){
    if(view.status=='available'&&value!=null){
      _lastPresentation=value;_position.value=value;_source.value=LocationSource.values.byName(view.source);
    }
    _status.value=LocationServiceStatus.values.byName(view.status);
  }
  Position? _positionFrom(_View v){
    final row=v.row?.toDart;if(row==null)return null;final ext=v.extra.toDart;
    double x(int i)=>row[i].toDartDouble;double e(int i)=>ext[i].toDartDouble;
    bool has(int bit)=>(v.flags&(1<<bit))!=0;
    return Position(latitude:x(0),longitude:x(1),
      timestamp:DateTime.fromMicrosecondsSinceEpoch(x(2).toInt()*1000+v.micros,isUtc:has(2)),
      altitude:x(3),altitudeAccuracy:x(4),accuracy:x(5),heading:x(6),speed:x(7),headingAccuracy:e(0),speedAccuracy:e(1),
      verticalSpeed:e(2),verticalSpeedAccuracy:e(3),floor:has(0)?int.parse(v.floorText):null,isMocked:has(1),
      hasAccuracy:has(3),hasAltitude:has(4),hasAltitudeAccuracy:has(5),hasHeading:has(6),hasHeadingAccuracy:has(7),
      hasSpeed:has(8),hasSpeedAccuracy:has(9),hasVerticalSpeed:has(10),hasVerticalSpeedAccuracy:has(11));
  }
}
