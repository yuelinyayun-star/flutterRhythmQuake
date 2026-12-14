import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/services/sources/china_weather_hourly_service.dart';
import 'package:flutterrhythmquake/widgets/ui/weather_home_bento.dart';

void main() {
  testWidgets('minute rain never reserves space for missing or dry data', (
    tester,
  ) async {
    Future<void> show(WeatherMinuteRainData? data) => tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: 320,
            child: WeatherMinuteRainBento(data: data),
          ),
        ),
      ),
    );
    await show(null);
    expect(tester.getSize(find.byType(WeatherMinuteRainBento)).height, 0);
    await show(
      WeatherMinuteRainData(
        headline: '测试占位',
        points: [(minute: 0, intensity: 0), (minute: 120, intensity: 0)],
      ),
    );
    expect(tester.getSize(find.byType(WeatherMinuteRainBento)).height, 0);
    expect(find.text('测试占位'), findsNothing);
    await show(
      WeatherMinuteRainData(
        headline: '测试预报原文',
        points: [
          (minute: 0, intensity: 0),
          (minute: 16, intensity: .3),
          (minute: 90, intensity: .65),
          (minute: 120, intensity: 0),
        ],
      ),
    );
    expect(find.text('测试预报原文'), findsOneWidget);
    expect(find.text('未来 2 小时'), findsOneWidget);
    expect(find.text('大雨'), findsOneWidget);
    expect(find.text('120分'), findsOneWidget);
    expect(find.byType(BackdropFilter), findsNothing);
  });

  testWidgets(
    'daily only displays the first eight days without dropping source data',
    (tester) async {
      final outlook = parseChinaWeatherOutlook(
        File('test/fixtures/china_weather_hourly/yiwu_outlook.js')
            .readAsStringSync(),
      );
      final now = outlook.days.first.date;
      final days = outlook.upcoming(now);
      final state = ChinaWeatherHourlyState(areaName: '义乌', outlook: outlook);
      await tester.pumpWidget(
        MaterialApp(
          home: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 320,
              child: SingleChildScrollView(
                child: WeatherDailyBento(state: state, now: now),
              ),
            ),
          ),
        ),
      );
      final daily = find.byKey(
        const PageStorageKey('weather-home-daily-scroll'),
      );
      expect(daily, findsOneWidget);
      expect(days.length, greaterThan(8));
      expect(find.text('义乌 · 未来 8 天'), findsOneWidget);
      for (var i = 0; i < days.length; i++) {
        final row = find.byKey(
          ValueKey('weather-home-day-${days[i].date.toIso8601String()}'),
        );
        expect(row, i < 8 ? findsOneWidget : findsNothing);
      }
      expect(outlook.upcoming(now), days);
      await tester.pumpWidget(
        MaterialApp(
          home: SingleChildScrollView(
            child: WeatherDailyBento(state: state, now: now, compact: true),
          ),
        ),
      );
      expect(find.text('未来 8 天'), findsOneWidget);
      expect(
        find.byKey(
          ValueKey('weather-home-day-${days[7].date.toIso8601String()}'),
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(
          ValueKey('weather-home-day-${days[8].date.toIso8601String()}'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(of: daily, matching: find.byType(Scrollable)),
        findsNothing,
      );
      expect(find.byType(BackdropFilter), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
