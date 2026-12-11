import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/core/utils/quake_time.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/eew_identity_20261013/reports.original.json')
        .readAsStringSync(),
  ) as List;
  Map<String, dynamic> original(String api, String source) =>
      Map<String, dynamic>.from(
        (fixture.singleWhere(
              (item) => item['api'] == api && item['source'] == source,
            ) as Map)['raw']
            as Map,
      );

  UnifiedQuakeData decodeWhews(Map<String, dynamic> raw) =>
      QuakeEventAdapter.convertWhews('kma_eew', raw)!;

  test('KMA WHEWS original UTC+8 clock and epoch agree across midnight', () {
    final raw = original('whews-overseas', 'kma_eew');
    final event = decodeWhews(raw);
    final expectedOrigin = DateTime.utc(2021, 12, 13, 23, 19, 16);
    expect(event.timeZone, 8);
    expect(QuakeTime.unifiedInstantUtc(event), expectedOrigin);
    expect(raw['originTime'], expectedOrigin.millisecondsSinceEpoch);
    expect(
      QuakeTime.unifiedInstantUtc(event, value: event.reportTime),
      DateTime.utc(2021, 12, 14, 8, 20, 9),
    );
    expect(event.sourcePayload?['shockTime'], raw['shockTime']);
    expect(event.sourcePayload?['createTime'], raw['createTime']);
  });

  test('KMA WHEWS origin epoch works without its duplicate wall clock', () {
    // Test-only omission from a copy of the original captured packet.
    final raw = original('whews-overseas', 'kma_eew');
    final expectedOrigin = DateTime.fromMillisecondsSinceEpoch(
      raw['originTime'] as int,
      isUtc: true,
    );
    final event = decodeWhews({...raw}..remove('shockTime'));
    expect(event.timeZone, 8);
    expect(QuakeTime.unifiedInstantUtc(event), expectedOrigin);
  });

  test('KMA Jian official originTime is an absolute millisecond timestamp', () {
    final raw = original('jian', 'kma-eew');
    final event = QuakeEventAdapter.convertJian('kma-eew', raw)!;
    expect(event.timeZone, 9);
    final actual = QuakeTime.unifiedInstantUtc(event);
    expect(actual, DateTime.utc(2021, 12, 14, 8, 19, 16));
    expect(actual.millisecondsSinceEpoch, raw['originTime']);
    expect(event.sourcePayload?['originTime'], raw['originTime']);
  });
}
