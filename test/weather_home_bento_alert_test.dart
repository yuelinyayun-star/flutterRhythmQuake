import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:flutterrhythmquake/models/weather_alarm.dart';
import 'package:flutterrhythmquake/providers/quake_provider.dart';
import 'package:flutterrhythmquake/widgets/ui/ui_runtime_flags.dart';
import 'package:flutterrhythmquake/widgets/ui/weather_marquee.dart';

class _WeatherSource extends Fake implements QuakeProvider {
  @override
  WeatherAlarm? weatherAlarm;
  @override
  final weatherListenable = ValueNotifier<int>(0);
}

void main() {
  testWidgets(
    'home alert uses feed fields, expands, and occupies no space when hidden',
    (tester) async {
      final source = _WeatherSource();
      final flag = UiRuntimeFlags.weatherMarqueeEnabledNotifier;
      final previous = flag.value;
      addTearDown(() {
        flag.value = previous;
      });
      flag.value = true;
      const card = WeatherHomeAlertCard();
      await tester.pumpWidget(
        InheritedProvider<QuakeProvider>.value(
          value: source,
          child: const MaterialApp(home: Center(child: card)),
        ),
      );
      expect(tester.getSize(find.byType(WeatherHomeAlertCard)), Size.zero);
      final alarm = WeatherAlarm(
        id: 'example',
        effective: '09:32',
        type: '0101',
        headline: '模拟测试标题',
        description: '模拟测试正文。' * 30,
      );
      source.weatherAlarm = alarm;
      source.weatherListenable.value++;
      await tester.pumpAndSettle();
      expect(find.text(alarm.effective), findsOneWidget);
      expect(find.text(alarm.levelLabel), findsOneWidget);
      expect(tester.widget<Text>(find.text(alarm.description)).maxLines, 2);
      await tester.tap(find.text(alarm.headline));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.text(alarm.description)).maxLines,
        isNull,
      );
      expect(find.byType(BackdropFilter), findsNothing);
      flag.value = false;
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(WeatherHomeAlertCard)), Size.zero);
    },
  );
}
