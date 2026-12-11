import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/foreground_station_payload.dart';
import 'package:flutterrhythmquake/services/nied_display_frame.dart';
import 'package:flutterrhythmquake/services/sources/nied_monitor.dart';
import 'package:flutterrhythmquake/widgets/map/nied_display_catalogue.dart';
import 'package:latlong2/latlong.dart';

/// Original frozen Yahoo sitelist and frame from the project capture archive.
/// This desktop regression is opt-in when the ignored capture archive is
/// available; CI still runs the synthetic typed display tests.
final fixture = Directory(
  Platform.environment['RQ_YAHOO_TEST_CAPTURE'] ??
      'tmp/captures/20260610_180130_jst_nara_m36',
);

Map<String, dynamic> jsonFile(String name) {
  final bytes = File('${fixture.path}/$name').readAsBytesSync();
  final body = bytes.length > 1 && bytes[0] == 0x1f && bytes[1] == 0x8b
      ? gzip.decode(bytes)
      : bytes;
  return jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
}

void main() {
  test('Yahoo original 1725-row capture preserves ordered catalogue and station paint', () {
    final sites = jsonFile('sitelist.json');
    final raw = (jsonFile('20260610180130.yahoo.json')['realTimeData'] as Map);
    expect(sites['siteConfigId'], raw['siteConfigId']);
    expect(raw['dataTime'], '2026-06-10T18:01:30+09:00');
    final positions = sites['items'] as List;
    final rows = jsonFile('stations.json')['stations'] as List;
    final intensity = raw['intensity'] as String;
    expect(positions.length, 1725);
    expect(positions.length, intensity.length);
    // Same source wall-clock path as _parseTimeKey for this fixture's ISO
    // dataTime, not an inferred conversion of the original timestamp.
    final stamp = DateTime(2026, 6, 10, 18, 1, 30);
    double tenth(num v) => (v * 10).roundToDouble() / 10;

    var lastMatch = -1;
    final observations = <NiedStation>[];
    for (var i = 0; i < positions.length; i++) {
      final (lat, lng) = (positions[i][0] as num, positions[i][1] as num);
      Map? metadata;
      for (var j = lastMatch + 1; j < lastMatch + 11 && j < rows.length; j++) {
        final row = rows[j] as Map;
        if (tenth(row['lat'] as num) == tenth(lat) &&
            tenth(row['lng'] as num) == tenth(lng)) {
          metadata = row;
          lastMatch = j;
          break;
        }
      }
      observations.add(
        NiedStation(
            id: i,
            code: metadata?['code'] as String? ?? 'YAH$i',
            name: metadata?['name'] as String? ?? '',
            coordinate: LatLng(
              (metadata?['lat'] as num? ?? lat).toDouble(),
              (metadata?['lng'] as num? ?? lng).toDouble(),
            ),
            network: metadata?['network'] as String? ?? 'K-NET',
            prefecture: metadata?['pref'] as String? ?? '',
            expireSeconds: NiedStation.kaExpireSeconds,
          )
          ..lastDataTime = stamp
          ..lastUpdate = stamp
          ..update(intensity.codeUnitAt(i) - 100),
      );
    }

    final payload = ForegroundStationPayload.nied(
      observations,
      source: 'yahoo',
      includeTrackingHistory: false,
    );
    final old = ForegroundStationPayload.decodeNied(payload['stations']);
    final directory = NiedDisplayCatalogue.fromStations(old)!;
    const epoch = 3;
    final packet = NiedDisplayFrame.decode(
      NiedDisplayFrame.encodeStations(
        observations,
        generation: epoch,
        frameStampMicros: stamp.microsecondsSinceEpoch,
      )!,
    )!;
    final view = directory.bind(
      packet,
      generation: epoch,
      acceptedFrameStampMicros: stamp.microsecondsSinceEpoch,
      authoritativeLiveVisible: true,
    )!;
    expect(view.length, old.length);
    expect(
      DateTime.fromMicrosecondsSinceEpoch(packet.frameStampMicros),
      old.first.lastDataTime,
    );
    for (var i = 0; i < old.length; i++) {
      final item = view[i], reference = old[i];
      expect(item.id, reference.id);
      expect(item.coordinate, reference.coordinate);
      expect(item.level, reference.level);
      expect(item.missing, reference.isRealtimeObservationMissing);
      expect(view.codeAt(i), reference.code);
      expect(view.prefectureAt(i), reference.prefecture);
    }
    final reordered = NiedDisplayCatalogue.fromStations(old.reversed.toList())!;
    expect(
      reordered.bind(
        packet,
        generation: epoch,
        acceptedFrameStampMicros: stamp.microsecondsSinceEpoch,
        authoritativeLiveVisible: true,
      ),
      isNull,
    );
  }, skip: !fixture.existsSync());
}
