import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/mobile/notifications/mobile_notification_channels.dart';
import 'package:flutterrhythmquake/mobile/shell/alert_tab_linker.dart';
import 'package:flutterrhythmquake/mobile/shell/mobile_shell.dart';
import 'package:flutterrhythmquake/mobile/state/mobile_feed_scope.dart';

import 'live_overlay_test.dart' show fakeResolve;
import 'support/fake_feed.dart';

void main() {
  late FakeSource source;
  late MobileShellController shell;
  late ValueNotifier<AlertAutoSwitch> pref;

  setUp(() {
    source = FakeSource();
    shell = MobileShellController(MobileTab.reports);
    pref = ValueNotifier(AlertAutoSwitch.warnings);
  });

  Widget app() => MaterialApp(
    home: MobileFeedScope(
      source: source,
      builder: (_) => AlertTabLinker(
        controller: shell,
        resolver: fakeResolve,
        preference: pref,
        child: const SizedBox.expand(),
      ),
    ),
  );

  Future<void> push(WidgetTester tester, List<Object> events) async {
    source.liveEvents = events.cast();
    source.tick();
    await tester.pump();
  }

  testWidgets('warning switches to live; forecast shows banner', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    await push(tester, [eew('f')]);
    expect(shell.value, MobileTab.reports);
    expect(find.byKey(const ValueKey('alert-banner')), findsOneWidget);
    expect(find.text('place-f  M6.0'), findsOneWidget);

    // Same alert updated: no second trigger, banner stays.
    await push(tester, [eew('f')]);
    expect(shell.value, MobileTab.reports);

    // Escalation to warning switches.
    await push(tester, [eew('f', warn: true)]);
    expect(shell.value, MobileTab.live);
    expect(find.byKey(const ValueKey('alert-banner')), findsNothing);
  });

  testWidgets('banner tap switches; banner goes when alert ends', (
    tester,
  ) async {
    await tester.pumpWidget(app());
    await push(tester, [eew('f')]);
    await tester.tap(find.byKey(const ValueKey('alert-banner')));
    await tester.pump();
    expect(shell.value, MobileTab.live);

    shell.value = MobileTab.weather;
    await push(tester, [eew('g')]);
    expect(find.byKey(const ValueKey('alert-banner')), findsOneWidget);
    await push(tester, []);
    expect(find.byKey(const ValueKey('alert-banner')), findsNothing);
  });

  testWidgets('preference: all / never', (tester) async {
    await tester.pumpWidget(app());
    pref.value = AlertAutoSwitch.never;
    await push(tester, [eew('w', warn: true)]);
    expect(shell.value, MobileTab.reports);
    expect(find.byKey(const ValueKey('alert-banner')), findsOneWidget);

    pref.value = AlertAutoSwitch.all;
    await push(tester, [eew('w', warn: true), eew('f')]);
    expect(shell.value, MobileTab.live);
  });

  testWidgets('reports never interrupt', (tester) async {
    await tester.pumpWidget(app());
    source.catalog.value++;
    await push(tester, [info('i')]);
    expect(shell.value, MobileTab.reports);
    expect(find.byKey(const ValueKey('alert-banner')), findsNothing);
  });

  test('notification channel mapping', () {
    expect(
      MobileNotificationChannel.forEvent(eew('w', warn: true)),
      MobileNotificationChannel.emergencyAlert,
    );
    expect(
      MobileNotificationChannel.forEvent(eew('f')),
      MobileNotificationChannel.earthquakeReport,
    );
    expect(
      MobileNotificationChannel.forEvent(eew('c', warn: true, canceled: true)),
      MobileNotificationChannel.earthquakeReport,
    );
    expect(
      MobileNotificationChannel.forEvent(info('i')),
      MobileNotificationChannel.earthquakeReport,
    );
    expect(
      MobileNotificationChannel.forTsunamiGrade('majorWarning'),
      MobileNotificationChannel.emergencyAlert,
    );
    expect(
      MobileNotificationChannel.forTsunamiGrade('watch'),
      MobileNotificationChannel.tsunamiVolcano,
    );
    expect(
      MobileNotificationChannel.emergencyAlert.darwinDetails.interruptionLevel,
      InterruptionLevel.timeSensitive,
    );
    expect(
      MobileNotificationChannel.values.map((c) => c.id).toSet().length,
      4,
    );
  });
}
