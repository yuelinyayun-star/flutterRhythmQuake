import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_weather_home.dart';

void main() {
  const scrim = ValueKey('weather-background-scrim');
  for (final desktop in [false, true]) {
    testWidgets(
      'weather home uses real art and contrast by state (${desktop ? 'desktop' : 'mobile'})',
      (tester) async {
        Future<void> show(String code) async {
          await tester.pumpWidget(
            MaterialApp(
              home: SizedBox.expand(
                child: WeatherHomeBackdrop(
                  key: const ValueKey('weather-under-test'),
                  desktop: desktop,
                  background: mobileWeatherBackground(code),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);
        }

        for (final (code, asset, bright) in const [
          ('d00', 'clear_day', true),
          ('n00', 'clear_night', false),
          ('d01', 'cloudy_day', true),
          ('n02', 'cloudy_night', false),
          ('d07', 'rain', false),
          ('d04', 'storm', false),
          ('d14', 'snow', true),
          ('d53', 'fog', false),
          ('d32', 'fog', false),
          ('n49', 'fog', false),
        ]) {
          await show(code);
          final image = tester.widget<Image>(
            find.byKey(ValueKey('weather-background-$asset')),
          );
          expect(
            (image.image as ResizeImage).imageProvider,
            AssetImage('assets/images/weather/$asset.png'),
          );
          expect(find.byType(Image), findsOneWidget);
          final bg =
              tester.widget<DecoratedBox>(find.byKey(scrim)).decoration
                  as BoxDecoration;
          final gradient = bg.gradient! as LinearGradient;
          expect(
            gradient.colors,
            bright
                ? const [
                    Color(0x6B0F172A),
                    Color(0x590F172A),
                    Color(0xA60B1220),
                  ]
                : const [
                    Color(0x380F172A),
                    Color(0x470F172A),
                    Color(0x8C0B1220),
                  ],
          );
          expect(find.byType(BackdropFilter), findsNothing);
        }
        for (final unknown in ['', 'd99']) {
          await show(unknown);
          expect(find.byType(Image), findsNothing);
          expect(find.byKey(scrim), findsNothing);
          final neutral = find.descendant(
            of: find.byKey(const ValueKey('weather-under-test')),
            matching: find.byWidgetPredicate(
              (w) => w is ColoredBox && w.color == const Color(0xFF1B2638),
            ),
          );
          expect(neutral, findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
