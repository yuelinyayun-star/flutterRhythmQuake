import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutterrhythmquake/providers/quake_provider.dart';
import 'package:flutterrhythmquake/services/sources/china_weather_hourly_service.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_weather_home.dart';

void main() {
  testWidgets('手机首页滚动时紧凑标题淡入、操作栏不动、回到顶部恢复', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final provider = QuakeProvider();
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: provider,
        child: MaterialApp(
          home: Scaffold(
            body: MobileWeatherHome(
              state: const ChinaWeatherHourlyState(areaName: '义乌'),
              stationTemperature: 12,
              station: const SizedBox(height: 1000),
              onMap: () {},
              onLayers: () {},
              onLocate: () {},
            ),
          ),
        ),
      ),
    );
    final compact = find.byKey(
      const ValueKey('mobile-weather-compact-summary'),
    );
    final mapAction = find.byKey(const ValueKey('mobile-weather-map-entry'));
    final initialTop = tester.getTopLeft(mapAction);
    final scroll = tester
        .state<ScrollableState>(
          find
              .descendant(
                of: find.byKey(
                  const PageStorageKey('mobile-weather-home-scroll'),
                ),
                matching: find.byType(Scrollable),
              )
              .first,
        )
        .position;
    expect(tester.widget<Opacity>(compact).opacity, 0);
    scroll.jumpTo(84);
    await tester.pump();
    expect(tester.widget<Opacity>(compact).opacity, inExclusiveRange(0.0, 1.0));
    scroll.jumpTo(180);
    await tester.pump();
    expect(tester.widget<Opacity>(compact).opacity, 1);
    expect(
      find.descendant(of: compact, matching: find.text('义乌 · 12°')),
      findsOneWidget,
    );
    expect(tester.getTopLeft(mapAction), initialTop);
    expect(mapAction.hitTestable(), findsOneWidget);
    scroll.jumpTo(0);
    await tester.pump();
    expect(tester.widget<Opacity>(compact).opacity, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    provider.dispose();
  });
}
