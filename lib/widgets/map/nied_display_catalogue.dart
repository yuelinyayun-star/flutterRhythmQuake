import 'dart:typed_data';
import '../../services/sources/nied_source_station_frame.dart' show HostedNiedRows;
import 'package:latlong2/latlong.dart';

import '../../services/nied_display_frame.dart';
import '../../services/sources/nied_monitor.dart';
import '../../services/nied_display_detection_frame.dart';
import '../../services/sources/shake_detection_service.dart';

typedef NiedDisplayObservation = ({
  int id,
  LatLng coordinate,
  int level,
  bool missing,
});

typedef _NiedStationMeta = ({
  int id,
  LatLng coordinate,
  String code,
  String name,
  String network,
  String prefecture,
  int expireSeconds,
});

/// Geometry captured once from the already accepted station catalogue.
/// A binary display frame may change paint, but never positions/topology.
class NiedDisplayCatalogue {
  NiedDisplayCatalogue._(this._stations, this.signature);

  final List<_NiedStationMeta> _stations;
  final int signature;

  /// Decode only fixed metadata when the owner changes catalogue version. No
  /// per-row station objects, detector state or time histories are built here.
  static NiedDisplayCatalogue fromOwnerBytes(Uint8List bytes,NiedDisplayFrame frame) {
    final meta=HostedNiedRows.decodeCatalogue(bytes);
    if(meta.length!=frame.count) throw const FormatException('NIED catalogue length');
    final rows=<_NiedStationMeta>[];
    final record=ByteData(20), seen=<int>{};
    final keyBytes=record.buffer.asUint8List();
    var hash=0x811c9dc5;
    for(var i=0;i<meta.length;i++){
      final r=meta[i] as List;
      final id=r[0] as int,lat=r[3] as double,lng=r[4] as double;
      if(id!=frame.stationIdAt(i)||!seen.add(id)||!lat.isFinite||!lng.isFinite) {
        throw const FormatException('NIED catalogue identity');
      }
      record.setUint32(0,id,Endian.little);record.setFloat64(4,lat,Endian.little);
      record.setFloat64(12,lng,Endian.little);
      for(final b in keyBytes){ hash=((hash^b)*0x01000193)&0xffffffff; }
      rows.add((id:id,coordinate:LatLng(lat,lng),code:r[1] as String,name:r[2] as String,
        network:r[5] as String,prefecture:r[6] as String,expireSeconds:r[9] as int));
    }
    if(hash!=frame.catalogueSignature) throw const FormatException('NIED catalogue geometry');
    return NiedDisplayCatalogue._(List.unmodifiable(rows),hash);
  }

  static NiedDisplayCatalogue? fromStations(List<NiedStation> stations) {
    final signature = NiedDisplayFrame.signatureOf(stations);
    if (signature == null) return null;
    return NiedDisplayCatalogue._(
      List.unmodifiable([
        for (final s in stations)
          (
            id: s.id,
            coordinate: s.coordinate,
            code: s.code,
            name: s.name,
            network: s.network,
            prefecture: s.prefecture,
            expireSeconds: s.expireSeconds,
          ),
      ]),
      signature,
    );
  }

  /// Accept only a complete frame paired to the active live observation
  /// generation and exact accepted frame time, never solely the bridge version
  /// (which proves transport order, not observation or replay ownership).
  NiedDisplayView? bind(
    NiedDisplayFrame frame, {
    required int generation,
    required int acceptedFrameStampMicros,
    required bool authoritativeLiveVisible,
  }) {
    if (!authoritativeLiveVisible ||
        frame.replay ||
        frame.generation != generation ||
        frame.frameStampMicros != acceptedFrameStampMicros ||
        frame.catalogueSignature != signature ||
        frame.count != _stations.length) {
      return null;
    }
    for (var i = 0; i < frame.count; i++) {
      if (frame.stationIdAt(i) != _stations[i].id) return null;
    }
    return NiedDisplayView._(this, frame);
  }
}

/// A typed lazy display view. No copy of per-station histories, timers,
/// objects, coordinates, or JS/Dart maps; existing UI policies can read these
/// values exactly as they read the equivalent live observation today.
class NiedDisplayView {
  NiedDisplayView._(this.catalogue, this.frame);
  final NiedDisplayCatalogue catalogue;
  final NiedDisplayFrame frame;

  int get length => frame.count;
  int levelAt(int index) => frame.levelAt(index);
  bool isActiveAt(int index) => frame.isActiveAt(index);
  LatLng coordinateAt(int index) => catalogue._stations[index].coordinate;
  String codeAt(int index) => catalogue._stations[index].code;
  String prefectureAt(int index) => catalogue._stations[index].prefecture;

  /// Only for the selected public sidebar record, never for the full frame.
  NiedStation materializeSummaryStation(int index) {
    final s = catalogue._stations[index];
    return NiedStation(
      id: s.id,
      code: s.code,
      name: s.name,
      coordinate: s.coordinate,
      network: s.network,
      prefecture: s.prefecture,
      expireSeconds: s.expireSeconds,
      level: levelAt(index),
    )..isActive = isActiveAt(index);
  }

  NiedDisplayObservation operator [](int index) {
    final geo = catalogue._stations[index];
    return (
      id: geo.id,
      coordinate: geo.coordinate,
      level: frame.levelAt(index),
      missing: frame.missingAt(index),
    );
  }
}

/// Decode only compatible detection display data, not observations or routing
/// events. Sound/expiry are carried on the ordered authoritative control stream.
ShakeDetectionSnapshot unpackNiedDisplayDetection(NiedDisplayDetectionFrame d) {
  final areas = <int, double>{};
  final cells = <String, NiedDetectionGridCell>{};
  for (var i = 0; i < d.areaCount; i++) {
    if (areas.containsKey(d.areaIdAt(i)))
      throw const FormatException('Duplicate NIED area');
    areas[d.areaIdAt(i)] = d.areaShindoAt(i);
  }
  for (var i = 0; i < d.gridCount; i++) {
    final key = d.gridKeyAt(i);
    if (cells.containsKey(key))
      throw const FormatException('Duplicate NIED cell');
    cells[key] = NiedDetectionGridCell(
      center: LatLng(d.gridLatitudeAt(i), d.gridLongitudeAt(i)),
      level: d.gridLevelAt(i),
      shindo: d.gridShindoAt(i),
    );
  }
  return ShakeDetectionSnapshot(
    stage: d.stage,
    weakCount: d.weakCount,
    detectedCount: d.detectedCount,
    strongCount: d.strongCount,
    maxShindo: d.maxShindo,
    detectedStations: List.unmodifiable([
      for (var i = 0; i < d.stationCount; i++)
        DetectedStationEntry(
          code: d.stationCodeAt(i),
          prefecture: d.stationPrefectureAt(i),
          level: d.stationLevelAt(i),
          jmaShindo: d.stationJmaShindoAt(i),
          detectState: d.stationDetectStateAt(i),
          detectReason: d.stationDetectReasonAt(i),
        ),
    ]),
    hypoLat: d.hypoLat,
    hypoLng: d.hypoLng,
    hypoDepth: d.hypoDepth,
    hypoConfidence: d.hypoConfidence,
    subAreaShindo: Map.unmodifiable(areas),
    gridCells: Map.unmodifiable(cells),
  );
}
