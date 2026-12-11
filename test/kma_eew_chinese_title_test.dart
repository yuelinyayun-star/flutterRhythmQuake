import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/eew_event_group.dart';
import 'package:flutterrhythmquake/models/unified_event_presentation.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/providers/quake_provider.dart';
import 'package:flutterrhythmquake/services/android_eew_notification.dart';
import 'package:flutterrhythmquake/services/debug/history_replay.dart';
import 'package:flutterrhythmquake/services/external_subtitle_timeline.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/widgets/ui/history_panel.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_presentation.dart';
import 'package:provider/provider.dart';

class HistoryProvider extends ChangeNotifier implements QuakeProvider {
  @override
  final historyReplay = HistoryReplayController(
    onReport: (_) {},
    onClear: (_) {},
  );
  @override
  final historyListenable = ValueNotifier<int>(0);
  @override
  final List<EewEventGroup> eewHistory;
  HistoryProvider(this.eewHistory);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  void dispose() {
    historyReplay.dispose();
    historyListenable.dispose();
    super.dispose();
  }
}

const agency = '韩国气象厅';

Map<String, Object?> overlay(UnifiedQuakeData event) =>
    MobileEewCardPresentation(event)
        .frame(local: (label: '', value: '—', accent: 0), sCountdown: null);

void verifyTitles(UnifiedQuakeData event, String base) {
  final report = event.displayReportNumText.trim();
  final full = report.isEmpty ? base : '$base $report';
  expect(event.displayTitleText, base);
  expect(UnifiedEventPresentation.fromEvent(event).title, full);
  expect(overlay(event)['title'], full);
  expect(
    AndroidEewNotification.frame(
      event,
      latitude: null,
      longitude: null,
    )['title'],
    full,
  );
  final timeline = ExternalSubtitleTimeline()..update([event], 0);
  expect(
    timeline.frame(0).firstWhere((line) => line.style == 'eewTitle').text,
    base,
  );
}

void main() {
  final rows = (jsonDecode(
    File('test/fixtures/eew_identity_20261013/reports.original.json')
        .readAsStringSync(encoding: utf8),
  ) as List).cast<Map>();
  Map<String, dynamic> sourceReport(String api, String source) =>
      Map<String, dynamic>.from(
        rows.singleWhere(
              (row) => row['api'] == api && row['source'] == source,
            )['raw']
            as Map,
      );

  test('captured Jian and WHEWS warning titles survive history compaction', () {
    final jian = QuakeEventAdapter.convertJian(
      'kma-eew',
      sourceReport('jian', 'kma-eew'),
    )!;
    final whews = QuakeEventAdapter.convertWhews(
      'kma_eew',
      sourceReport('whews-overseas', 'kma_eew'),
    )!;
    for (final event in [jian, whews]) {
      expect(event.sourcePayload?['infoTypeName'], '지진조기경보');
      verifyTitles(event, '${agency}地震预警');
      final stored = event.copyWith(clearSourcePayload: true).toMap();
      expect(stored['sourcePayload'], isNull);
      expect(stored['titleText'], event.titleText);
      expect(stored['reportNumText'], event.reportNumText);
      verifyTitles(UnifiedQuakeData.fromMap(stored), '${agency}地震预警');
    }
  });

  test('KMA reports show Jian number or a display-only first report', () {
    final original = sourceReport('jian', 'kma-eew');
    expect(original.containsKey('number'), isFalse);
    expect(original.containsKey('serial'), isFalse);
    final old = QuakeEventAdapter.convertJian('kma-eew', original)!;
    expect(old.reportNumText, isEmpty);
    expect(old.hasReportSequence, isFalse);
    expect(old.displayReportNumText, '第1報');
    expect(overlay(old)['title'], '韩国气象厅地震预警 第1報');
    expect(UnifiedQuakeData.fromMap(old.toMap()).reportNumText, isEmpty);

    // Controlled variants verify the documented number field wins and
    // older serial transport remains compatible without altering the fixture.
    final numbered = QuakeEventAdapter.convertJian('kma-eew', {
      ...original,
      'number': 7,
      'serial': 2,
    })!;
    expect(numbered.reportNumText, '第7報');
    expect(numbered.displayReportNumText, '第7報');
    expect(numbered.hasReportSequence, isTrue);
    expect(overlay(numbered)['title'], '韩国气象厅地震预警 第7報');
    final legacy = QuakeEventAdapter.convertJian('kma-eew', {
      ...original,
      'serial': 2,
    })!;
    expect(legacy.reportNumText, '第2報');
    final invalid = QuakeEventAdapter.convertJian('kma-eew', {
      ...original,
      'number': 1.5,
    })!;
    expect(invalid.displayReportNumText, '第1報');
    expect(invalid.reportNumText, isEmpty);
    expect(invalid.hasReportSequence, isFalse);

    final rawWhews = sourceReport('whews-overseas', 'kma_eew');
    for (final input in [
      rawWhews,
      {...rawWhews, 'updates': 0},
    ]) {
      expect(
        QuakeEventAdapter.convertWhews('kma_eew', input)!.displayReportNumText,
        '第1報',
      );
    }
  });

  test('documented source product is distinct from warning policy and phase', () {
    for (final (api, source) in [
      ('jian', 'kma-eew'),
      ('whews-overseas', 'kma_eew'),
    ]) {
      // Controlled product-field variation: fixture shape, not a claim of
      // another captured earthquake. Other alert policy input stays unchanged.
      final raw = {...sourceReport(api, source), 'infoTypeName': '지진속보'};
      final event = (api == 'jian'
          ? QuakeEventAdapter.convertJian(source, raw)
          : QuakeEventAdapter.convertWhews(source, raw))!;
      expect(event.isWarn, isTrue);
      expect(event.sourcePayload?['phase'], 2);
      expect(event.sourcePayload?['infoTypeName'], '지진속보');
      verifyTitles(event, '${agency}地震速报');
    }
  });

  test('old KMA catalog information titles are shown in Chinese', () {
    for (final status in ['', '正式测定', '自动测定']) {
      final event = UnifiedQuakeData.empty.copyWith(
        source: 'kmaEqlist',
        titleText: '기상청 지진정보$status',
      );
      expect(
        UnifiedEventPresentation.fromEvent(event).title,
        '${agency}地震信息$status',
      );
      expect(event.toMap()['titleText'], '기상청 지진정보$status');
    }
  });

  testWidgets('legacy PEWS history title uses the shared Chinese title', (
    tester,
  ) async {
    final report = UnifiedQuakeData.fromMap(<String, dynamic>{
      'source': 'kmaEew', 'origin': 8, 'eventId': '2026011364',
      'isEew': true, 'isFinal': true, 'timeZone': 9,
      // The previous producer wrote this for every PEWS binary.
      'titleText': '기상청 지진조기경보', 'reportNumText': '第2報',
      'originTime': '2026-11-17T23:10:17', 'apiTypeLabel': 'KMA-PEWS',
      'magnitude': 3.6, 'depth': 20.0, 'maxIntensity': '4.0',
      'hypocenter': '경상북도',
    });
    verifyTitles(report, '${agency}地震信息');
    expect(report.toMap()['titleText'], '기상청 지진조기경보');
    expect(report.toMap()['reportNumText'], '第2報');
    final provider = HistoryProvider([
      EewEventGroup(
        eventId: report.eventId,
        firstArrivedAt: DateTime.utc(2026, 11, 17),
        reports: [report],
      ),
    ]);
    addTearDown(provider.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<QuakeProvider>.value(
        value: provider,
        child: const MaterialApp(home: Scaffold(body: HistoryPanel())),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('${agency}地震信息'), findsOneWidget);
    expect(find.text('기상청 지진조기경보'), findsNothing);
    expect(find.text('庆尚北道'), findsOneWidget);
    expect(find.text('경상북도'), findsNothing);
    expect(find.text('第2報'), findsOneWidget);
  });
}
