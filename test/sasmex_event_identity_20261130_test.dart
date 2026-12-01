import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutterrhythmquake/services/sources/sasmex_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('SASNO real revisions keep one warning identity and three reports',
      () async {
    SharedPreferences.setMockInitialValues({});
    final service = SasmexService();
    addTearDown(service.dispose);
    final rows = jsonDecode(File(
      'server/rhythmquake_gateway/tests/fixtures/sasno_20261130.json',
    ).readAsStringSync()) as List<dynamic>;
    final expectedIds = [
      '1796045777000',
      '1796045777000',
      '1796045777000',
      '1796045999000',
    ];
    final severities = ['Minor', 'Moderate', 'Severe', 'Minor'];
    final expectedReports = ['第1報', '第2報', '第3報', '第1報'];
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i] as Map<String, dynamic>;
      final original = row['original'] as Map<String, dynamic>;
      final epicenter = original['epicenter'] as Map<String, dynamic>;
      // Gateway wire contract verified independently by its Rust fixture test.
      final body = <String, dynamic>{
        'source': 'SASMEX',
        'id': row['eventId'],
        'eventId': expectedIds[i],
        'epochMs': (original['unix'] as int) * 1000,
        'updated': row['updated'],
        'region': original['region'],
        'lat': epicenter['latitude'],
        'lng': epicenter['longitude'],
        'severity': severities[i],
        'msgType': 'Alert',
        'original': original,
      };
      final event = (await service.acceptRelayFrameForTest({
        'type': 'update',
        'Data': body,
      }))!;
      expect(event.eventId, expectedIds[i]);
      expect(event.reportNumText, expectedReports[i]);
      expect(event.isWarn, i == 2);
      expect(event.sourcePayload, body);
    }
    await service.flushReportsForTest();
  });
}
