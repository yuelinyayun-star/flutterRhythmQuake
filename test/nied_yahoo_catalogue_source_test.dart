import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/nied_station_db.dart';
import 'package:flutterrhythmquake/services/sources/nied_yahoo_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'cold catalogue, missing observation, and config-reset stay ordered',
    () async {
      final row = NiedStationDb.stations.first;
      var catalogues = 0;
      var observations = 0;
      final service = NiedYahooService();
      final events = service.stationEvents
          .map(
            (event) => (
              catalogueOnly: event.catalogueOnly,
              ids: event.stations.map((station) => station.id).toList(),
              stamps: event.stations
                  .map((station) => station.lastDataTime)
                  .toList(),
            ),
          )
          .take(4)
          .toList();
      final legacyLengths = service.stationStream
          .map((rows) => rows!.length)
          .take(4)
          .toList();
      try {
        await http.runWithClient(
          () async {
            service.start();
            final actual = await events.timeout(const Duration(seconds: 7));
            expect(actual.map((event) => event.catalogueOnly), [
              true,
              false,
              false,
              true,
            ]);
            expect(actual.map((event) => event.ids), [
              [0],
              [0],
              [],
              [0],
            ]);
            expect(actual[0].stamps, [null]);
            expect(actual[1].stamps.single, isNotNull);
            expect(actual[2].stamps, isEmpty);
            expect(actual[3].stamps, [null]);
            expect(await legacyLengths, [1, 1, 0, 1]);
          },
          () => MockClient((request) async {
            final isCatalogue = request.url.path.contains('SiteList');
            final Object data;
            if (isCatalogue) {
              data = {
                'siteConfigId': ++catalogues == 1 ? 'initial' : 'replacement',
                'items': [
                  [row['lat'], row['lng']],
                ],
              };
            } else {
              data = {
                'realTimeData': {
                  'siteConfigId': ++observations == 1
                      ? 'initial'
                      : 'replacement',
                  'intensity': String.fromCharCode(
                    99,
                  ), // Real all-missing observation.
                  'dataTime': '2026/12/07 15:00:00',
                },
              };
            }
            return http.Response(jsonEncode(data), 200);
          }),
        );
      } finally {
        service.stop();
      }
    },
  );
}
