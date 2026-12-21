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
        lines: const ['A  3m'],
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
          infoPanelBuilder: (_) => const Text('info-panels'),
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

  testWidgets('calm: capsule only, no alert card, stations collapsed', (
    tester,
  ) async {
    phone(tester);
    await tester.pumpWidget(app());
    expect(find.text('监测中 · 12 个来源连线'), findsOneWidget);
    expect(find.byType(CompactAlertCard), findsNothing);
    expect(find.byType(ExpandedAlertCard), findsNothing);
    expect(find.text('stations'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('live-stations-toggle')));
    await tester.pump();
    expect(find.text('stations'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('live-status-capsule')));
    expect(sourcesOpened, 1);

    await tester.tap(find.byTooltip('信息面板'));
    await tester.pumpAndSettle();
    expect(find.text('info-panels'), findsOneWidget);
  });

  testWidgets('forecast: compact card, swipe between events', (tester) async {
    source.liveEvents = [eew('a'), eew('b')];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.pump();
    expect(find.byType(CompactAlertCard), findsOneWidget);
    expect(find.text('place-a'), findsOneWidget);
    expect(find.byKey(const ValueKey('alert-page-dots')), findsOneWidget);

    await tester.drag(find.byType(PageView), const Offset(-500, 0));
    await tester.pumpAndSettle();
    expect(find.text('place-b'), findsOneWidget);
  });

  testWidgets('warning: expanded card, collapse and re-expand', (tester) async {
    source.liveEvents = [eew('w', warn: true)];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.pump();
    expect(find.byType(ExpandedAlertCard), findsOneWidget);
    expect(find.text('12'), findsOneWidget); // countdown

    await tester.tap(find.byKey(const ValueKey('alert-collapse')));
    await tester.pumpAndSettle();
    expect(find.byType(ExpandedAlertCard), findsNothing);
    expect(find.byType(CompactAlertCard), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('alert-expand')));
    await tester.pumpAndSettle();
    expect(find.byType(ExpandedAlertCard), findsOneWidget);
  });

  testWidgets('strong local shaking expands a forecast-level EEW', (
    tester,
  ) async {
    source.liveEvents = [eew('strong')];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.pump();
    expect(find.byType(ExpandedAlertCard), findsOneWidget);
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
    expect(find.byType(ExpandedAlertCard), findsOneWidget);
    expect(find.text('place-w'), findsOneWidget);
  });

  testWidgets('tsunami warning is an alert; alerts end quietly', (
    tester,
  ) async {
    source.jmaTsunami.value = [tsunami('t', 'majorWarning')];
    phone(tester);
    await tester.pumpWidget(app());
    await tester.pump();
    expect(find.byType(ExpandedAlertCard), findsOneWidget);
    expect(find.text('A  3m'), findsOneWidget);

    source.jmaTsunami.value = const [];
    await tester.pumpAndSettle();
    expect(find.byType(ExpandedAlertCard), findsNothing);
    expect(find.byType(CompactAlertCard), findsNothing);
  });

  testWidgets('short landscape screen: warning card does not overflow', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(2532, 1170);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    source.liveEvents = [eew('w', warn: true), eew('a')];
    await tester.pumpWidget(app());
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(tester.takeException(), isNull);
    expect(find.byType(ExpandedAlertCard), findsOneWidget);
  });
}
