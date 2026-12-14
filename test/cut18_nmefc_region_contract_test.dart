import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/tsunami_message.dart';
import 'package:flutterrhythmquake/services/native_jma_tsunami.dart';
import 'package:flutterrhythmquake/services/tsunami_gauge_service.dart';
import 'package:flutterrhythmquake/services/tsunami_region_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('NMEFC 20240403 B3 original: normal regional products preserve ranges; no fabricated Japan site', () async {
    expect(NativeJmaTsunami.supported, true);
    final rec = jsonDecode(
      await File(
        'test/fixtures/tsunami_presentation_20261023/cases/nmefc_20240403_3.json',
      ).readAsString(),
    ) as Map;
    final payload = Map<String, dynamic>.from(rec['Data'] as Map);
    final obs = (payload['waterLevelMonitoring'] as List).single as Map;
    expect(
      [obs['stationName'], obs['time'], obs['maxWaveHeight']],
      ['石垣岛', '08:30', '30'],
    );
    final m = await TsunamiMessage.parseNmefcTsunamiAsync(payload);
    final now = m.reportInstantUtc!.add(const Duration(seconds: 1));
    expect(m.reportInstantUtc, DateTime.utc(2024, 4, 3, 1, 40));
    final regions = await TsunamiRegionService().load(m);
    expect(regions.length, 2);
    final plan = await TsunamiGaugeService().prepare(
      m,
      regions: regions,
      now: now,
    );
    final g = plan.atZoom(8).toList();
    expect(g, isNotEmpty);
    expect(g.any((r) => r.id.contains('石垣') || r.name.contains('石垣')), false);
    expect(
      g.any((r) => r.forecastFraction != null || r.observedFraction != null),
      false,
    );
    final details = plan.entries
        .expand((e) => e['details'] as List)
        .map((r) => r['value'].toString())
        .toList();
    expect(details, containsAll(<String>['花莲', '宜兰']));
    for (final range in ['100-300', '30-100']) {
      expect(details.any((s) => s.contains(range)), true);
    }
    print(
      'CUT18 NMEFC ordinary model coast regions=' +
          regions.length.toString() +
          ' gauges=' +
          g
              .map(
                (r) => [
                  r.id,
                  r.name,
                  r.latitude,
                  r.longitude,
                  r.forecastText,
                  r.forecastUnit,
                  r.observationText,
                  r.members,
                ],
              )
              .toString() +
          ' details=' +
          details.toString(),
    );
  });
}
