import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/eew_event_group.dart';
import 'package:flutterrhythmquake/models/unified_event_presentation.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/providers/quake_provider.dart';
import 'package:flutterrhythmquake/providers/map_state_provider.dart';
import 'package:flutterrhythmquake/services/android_eew_notification.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/widgets/ui/history_panel.dart';
import 'package:flutterrhythmquake/widgets/ui/alert_module.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_presentation.dart';
import 'package:flutterrhythmquake/widgets/ui/unified_intensity_badge_style.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'history_panel_layout_test.dart' show HistoryProvider;

class _AlertProvider extends QuakeProvider {
  _AlertProvider(UnifiedQuakeData event)
    : unifiedEvents = [event],
      super(startCatalogServices: false, nativeUnifiedEvents: false);
  @override
  final List<UnifiedQuakeData> unifiedEvents;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final rows = (jsonDecode(
    File('test/fixtures/eew_identity_20261013/reports.original.json')
        .readAsStringSync(encoding: utf8),
  ) as List).cast<Map<String, dynamic>>();

  Map<String, dynamic> captured(String api) => Map<String, dynamic>.from(
    rows.singleWhere(
          (report) =>
              report['api'] == api &&
              ['kma_eew', 'kma-eew'].contains(report['source']),
        )['raw']
        as Map,
  );

  UnifiedQuakeData whews({required bool zero}) {
    final raw = captured('whews-overseas');
    // Test-only telegram with explicit zero; keep the archived fixture intact.
    if (zero) raw.addAll({'maxMMI': 0, 'intensity': '0'});
    return QuakeEventAdapter.convertWhews('kma_eew', raw)!;
  }

  UnifiedQuakeData jian({required bool zero}) {
    final raw = captured('jian');
    if (zero) raw.addAll({'maxMMI': 0, 'intensity': '0'});
    return QuakeEventAdapter.convertJian('kma-eew', raw)!;
  }

  Map<String, Object?> overlay(UnifiedQuakeData event) =>
      MobileEewCardPresentation(event).frame(
        local: (label: '本地预估烈度', value: '—', accent: 0),
        sCountdown: null,
      );

  test('explicit KMA zero stays zero in live badge, overlay and Android notification', () {
    final input = [
      whews(zero: true),
      jian(zero: true),
      // Production PEWS/Rhythm already normalize binary MMI 0 as string 0.0.
      // Exercise their serialized event shape without changing the decoder.
      ...['KMA-PEWS', 'Rhythm'].map(
        (api) => UnifiedQuakeData.fromMap({
          ...whews(zero: true).toMap(),
          'origin': 8,
          'apiTypeLabel': api,
          'maxIntensity': '0.0',
        }),
      ),
    ];
    for (final event in input) {
      expect(
        double.tryParse(event.maxIntensity),
        0,
        reason: event.apiTypeLabel,
      );
      final presentation = UnifiedEventPresentation.fromEvent(event);
      expect(presentation.intensityValue, '0', reason: event.apiTypeLabel);
      expect(unifiedIntensityBadgeText(event, presentation), (
        label: '烈度',
        value: '0',
      ));
      expect(overlay(event)['maximum'], '0');
      expect(overlay(event)['maximumLabel'], '最大烈度');
      expect(
        AndroidEewNotification.frame(
          event,
          latitude: null,
          longitude: null,
        )['maximum'],
        '0',
      );
      final restored = UnifiedQuakeData.fromMap(event.toMap());
      expect(UnifiedEventPresentation.fromEvent(restored).intensityValue, '0');
    }
  });

  test(
    'KMA positive and missing values and other sources keep existing rules',
    () {
      for (final event in [whews(zero: false), jian(zero: false)]) {
        expect(UnifiedEventPresentation.fromEvent(event).intensityValue, 'VI');
        expect(overlay(event)['maximum'], 'VI');
      }
      final original = whews(zero: false);
      expect(
        UnifiedEventPresentation.fromEvent(original.copyWith(maxIntensity: '-'))
            .intensityValue,
        '-',
      );
      expect(
        UnifiedEventPresentation.fromEvent(
          original.copyWith(source: 'sa', maxIntensity: '0'),
        ).intensityValue,
        'I',
      );
    },
  );

  testWidgets('real history panel renders reported KMA zero, not Roman I', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final event = jian(zero: true);
    final provider = HistoryProvider([
      EewEventGroup(
        eventId: event.eventId,
        firstArrivedAt: DateTime.utc(2021, 12, 14),
        reports: [event],
      ),
    ]);
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<QuakeProvider>.value(
        value: provider,
        child: const MaterialApp(home: Scaffold(body: HistoryPanel())),
      ),
    );
    final card = find.byKey(ValueKey('history-summary-${event.eventId}'));
    expect(card, findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('0')), findsOneWidget);
    expect(find.descendant(of: card, matching: find.text('I')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('APP main alert renders zero rather than Roman I', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final provider = _AlertProvider(whews(zero: true));
    final mapState = MapStateProvider()..setShowEstimatedEpicenter(false);
    try {
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            ChangeNotifierProvider<QuakeProvider>.value(value: provider),
            ChangeNotifierProvider<MapStateProvider>.value(value: mapState),
          ],
          child: const MaterialApp(home: Scaffold(body: AlertModule())),
        ),
      );
      expect(find.text('0'), findsOneWidget);
      expect(find.text('I'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      provider.dispose();
      mapState.dispose();
      await tester.pump();
    }
  });
}
