import 'dart:async';

import 'package:flutterrhythmquake/services/weather_playback_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const nsmc = 'nsmcSatelliteCloudLayer';
const closed = 'Connection closed before full header was received';
const catalog =
    '{"returnCode":0,"ds":[{"dataDate":"20261210","dataTime":"080000"}]}';

void main() {
  test('same NSMC GET retries once and decodes successful catalog', () async {
    final requests = <http.Request>[];
    final controller = WeatherPlaybackController(
      autoPrepare: false,
      client: MockClient((request) async {
        requests.add(request);
        if (requests.length == 1)
          throw http.ClientException(closed, request.url);
        return http.Response(catalog, 200);
      }),
    );
    addTearDown(controller.dispose);
    controller.selectSource(nsmc);
    final errors = <String>[];
    controller.addListener(() {
      if (controller.error case final String error) errors.add(error);
    });
    await controller.load();
    expect(requests, hasLength(2));
    expect(requests.map((r) => r.method), everyElement('GET'));
    expect(requests.last.url, requests.first.url);
    expect(requests.first.url.host, 'data.nsmc.org.cn');
    expect(requests.last.headers, requests.first.headers);
    expect(controller.entries, hasLength(1));
    expect(controller.timeAt(0), DateTime.utc(2026, 12, 10, 8));
    expect(errors, isEmpty);
    expect(controller.loading, isFalse);
  });

  test('repeated pre-header close stops after exactly two attempts', () async {
    var calls = 0;
    final controller = WeatherPlaybackController(
      autoPrepare: false,
      client: MockClient((r) async {
        calls++;
        throw http.ClientException(closed, r.url);
      }),
    );
    addTearDown(controller.dispose);
    controller.selectSource(nsmc);
    await controller.load();
    expect(calls, 2);
    expect(controller.error, contains(closed));
    expect(controller.loading, isFalse);
  });

  for (final scenario in [
    'normal',
    'HTTP 418',
    'other transport error',
    'other catalog',
  ]) {
    test('does not retry $scenario', () async {
      var calls = 0;
      final controller = WeatherPlaybackController(
        autoPrepare: false,
        client: MockClient((r) async {
          calls++;
          if (scenario == 'normal') return http.Response(catalog, 200);
          if (scenario == 'HTTP 418') return http.Response('blocked', 418);
          throw http.ClientException(
            scenario == 'other catalog' ? closed : 'TLS failed',
            r.url,
          );
        }),
      );
      addTearDown(controller.dispose);
      controller.selectSource(
        scenario == 'other catalog' ? 'jmaSatelliteCloudLayer' : nsmc,
      );
      await controller.load();
      expect(calls, 1);
      expect(controller.error, scenario == 'normal' ? isNull : isNotNull);
    });
  }

  for (final dispose in [false, true]) {
    test(
      'cancels retry after ${dispose ? 'dispose' : 'source change'}',
      () async {
        var calls = 0;
        final controller = WeatherPlaybackController(
          autoPrepare: false,
          client: MockClient((r) async {
            calls++;
            throw http.ClientException(closed, r.url);
          }),
        );
        if (!dispose) addTearDown(controller.dispose);
        controller.selectSource(nsmc);
        final load = controller.load();
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (dispose) {
          controller.dispose();
        } else {
          controller.selectSource('radarChinaLayer');
        }
        await load;
        expect(calls, 1);
        expect(controller.error, isNull);
      },
    );
  }
}
