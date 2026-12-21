import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/state/active_alerts.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_live_card.dart';

import '../state/state_test_events.dart';

Widget _host(ActiveAlertsSnapshot alerts) => MaterialApp(
  home: Scaffold(
    body: Align(
      alignment: Alignment.bottomCenter,
      child: MobileEewLiveCard(alerts: alerts, sCountdown: (_) => 42),
    ),
  ),
);

void main() {
  testWidgets('single alert: no number, no other-count chip', (tester) async {
    final tracker = ActiveAlertsTracker()..update([testEew('jmaEew', 'a')]);
    await tester.pumpWidget(_host(tracker.snapshot));
    await tester.pump();
    expect(find.text('S波倒计时'), findsOneWidget);
    expect(find.text('00:42'), findsOneWidget);
    expect(find.textContaining('另有'), findsNothing);
    expect(find.text('1'), findsNothing);
  });

  testWidgets('two alerts: numbered, swipe to the other, back after 8 s', (
    tester,
  ) async {
    final tracker = ActiveAlertsTracker()
      ..update([
        testEew('jmaEew', 'a', secondsAgo: 10),
        testEew('cwaEew', 'b', warn: true),
      ]);
    final snapshot = tracker.snapshot;
    expect(snapshot.alerts, hasLength(2));
    await tester.pumpWidget(_host(snapshot));
    await tester.pump();
    await tester.pump();
    expect(find.text('另有 1 条'), findsOneWidget);
    final primaryIndex = '${snapshot.primary!.displayIndex}';
    final otherIndex = '${snapshot.others.single.displayIndex}';
    expect(find.text(primaryIndex), findsOneWidget);
    expect(find.byIcon(Icons.chevron_left), findsNothing);
    expect(find.byIcon(Icons.chevron_right), findsNothing);

    await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
    await tester.pumpAndSettle();
    expect(find.text(otherIndex), findsOneWidget);
    expect(find.text('另有 1 条'), findsNothing);

    await tester.pump(const Duration(seconds: 8));
    await tester.pumpAndSettle();
    expect(find.text('另有 1 条'), findsOneWidget);
  });
}
