import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/mobile/live/alert_card.dart';
import 'package:flutterrhythmquake/mobile/live/alert_view_data.dart';
import 'package:flutterrhythmquake/mobile/live/live_overlay.dart';
import 'package:flutterrhythmquake/mobile/state/mobile_feed_scope.dart';

import 'support/fake_feed.dart';

AlertViewData fakeResolve(BuildContext context, MobileAlert alert) =>
    switch (alert) {
      EewAlert(:final event) => AlertViewData(
        level: alert.level,
        title: 'EEW ${event.eventId}',
        place: 'place-${event.eventId}',
        accent: Colors.orange,
        magnitude: 'M6.0',
        depth: '10km',
        maximumLabel: '最大震度',
        maximum: '5+',
        localLabel: '本地预估震度',
        local: event.eventId == 'strong' ? '5-' : '2',
        countdownSeconds: 12,
      ),
      TsunamiAlert(:final group) => AlertViewData(
        level: alert.level,
        isTsunami: true,
        title: group.label,
        place: group.headline,
        accent: Colors.red,
        lines: const ['A  3m', 'B  1m'],
      ),
    };

void main() {
  late FakeSource source;
  var sourcesOpened = 0;

  setUp(() {
    source = FakeSource();
    sourcesOpened = 0;
  });

  void phone(WidgetTester tester) {
    tester.view.physicalSize = const Size(1170, 2532); // 390 x 844 @3x
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
  }

  Widget app() => MaterialApp(
    home: Scaffold(
      body: MobileFeedScope(
        source: source,
        builder: (_) => LiveOverlay(
          stations: const Text('stations'),
          infoPanel: const Text('info-panel'),
          onOpenSources: () => sourcesOpened++,
          onRecenter: () {},
          onOpenHistory: () {},
          sourceRevision: ValueNotifier(0),
          connectedSources: () => 12,
          resolver: fakeResolve,
        ),
      ),
    ),
  );

  final card = find.byType(AlertCard);
  AlertCard cardWidget(WidgetTester tester) => tester.widget<AlertCard>(card);

  testWidgets('calm: stations and info panel stay on the map, no card', (
    tester,
  ) async {
    phone(tester);
    await tester.pumpWidget(app());
    expect(find.text('监测中 · 12 个来源连线'), findsOneWidget);
    expect(find.text('stations'), findsOneWidget);
    expect(find.text('info-panel'), findsOneWidget);
    expect(card, findsNothing);

    await tester.tap(find.byKey(const ValueKey('live-status-capsule')));
    expect(sourcesOpened, 1);
    expect(find.byTooltip('回到中心'), findsOneWidget);
    expect(find.byTooltip('查看历史'), findsOneWidget);
  });

  testWidgets('forecast: compact card at the bottom, swipe between events', (
    tester,
  ) async {
    source.liveEvents = [eew('a'), eew('b')];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.pump();
    expect(card, findsOneWidget);
    expect(cardWidget(tester).expanded, isFalse);
    expect(find.text('place-a'), findsOneWidget);
    expect(find.text('1/2'), findsOneWidget);
    // The card is at the bottom; the map above it stays free.
    expect(
      tester.getTopLeft(card).dy,
      greaterThan(844 - AlertCard.compactHeight - 20),
    );

    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.text('place-b'), findsOneWidget);
    expect(find.text('2/2'), findsOneWidget);
  });

  testWidgets('warning: stays a bottom card; swipe up shows details', (
    tester,
  ) async {
    source.liveEvents = [eew('w', warn: true)];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.pump();
    expect(cardWidget(tester).expanded, isFalse);
    // Countdown in the compact card.
    expect(find.text('12 秒', findRichText: true), findsOneWidget);
    expect(find.text('S波到达'), findsNothing);

    await tester.drag(card, const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(cardWidget(tester).expanded, isTrue);
    expect(find.text('S波到达'), findsOneWidget);
    // Never more than about half the screen.
    expect(tester.getTopLeft(card).dy, greaterThan(844 * .35));

    // Down on the header closes it (the detail list itself scrolls).
    await tester.drag(find.text('place-w').first, const Offset(0, 200));
    await tester.pumpAndSettle();
    expect(cardWidget(tester).expanded, isFalse);

    await tester.tap(find.byKey(const ValueKey('alert-expand')));
    await tester.pumpAndSettle();
    expect(cardWidget(tester).expanded, isTrue);
    await tester.tap(find.byKey(const ValueKey('alert-collapse')));
    await tester.pumpAndSettle();
    expect(cardWidget(tester).expanded, isFalse);
  });

  testWidgets('strong local shaking does not cover the map', (tester) async {
    source.liveEvents = [eew('strong')];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.pump();
    expect(cardWidget(tester).expanded, isFalse);
    expect(find.text('本地 5-'), findsOneWidget);
  });

  testWidgets('new warning takes the first page over a forecast', (
    tester,
  ) async {
    source.liveEvents = [eew('a'), eew('b')];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.text('place-b'), findsOneWidget);

    source.liveEvents = [eew('a'), eew('b'), eew('w', warn: true)];
    source.tick();
    await tester.pumpAndSettle();
    expect(find.text('place-w'), findsOneWidget);
    expect(find.text('1/3'), findsOneWidget);
  });

  testWidgets('tsunami warning is an alert; alerts end quietly', (
    tester,
  ) async {
    source.jmaTsunami.value = [tsunami('t', 'majorWarning')];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.pump();
    expect(card, findsOneWidget);
    expect(find.text('A  3m 等 2 处'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('alert-expand')));
    await tester.pumpAndSettle();
    expect(find.text('B  1m'), findsOneWidget);

    source.jmaTsunami.value = const [];
    await tester.pumpAndSettle();
    expect(card, findsNothing);
  });

  testWidgets('short landscape screen: expanded card does not overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(2532, 1170);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    source.liveEvents = [eew('w', warn: true), eew('a')];
    await tester.pumpWidget(app());
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('alert-expand')).first);
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(tester.takeException(), isNull);
  });
}
