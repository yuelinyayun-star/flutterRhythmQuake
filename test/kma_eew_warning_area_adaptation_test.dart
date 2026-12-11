import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/core/utils/quake_time.dart';
import 'package:flutterrhythmquake/models/unified_event_presentation.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/providers/quake_provider.dart';
import 'package:flutterrhythmquake/services/background_event_processor.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/services/sources/whews_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final rows = (jsonDecode(
    File('test/fixtures/eew_identity_20261013/reports.original.json')
        .readAsStringSync(encoding: utf8),
  ) as List).cast<Map>();
  Map<String, dynamic> raw(String api, String source) =>
      Map<String, dynamic>.from(
        rows.singleWhere(
              (row) => row['api'] == api && row['source'] == source,
            )['raw']
            as Map,
      );
  final whewsRaw = raw('whews-overseas', 'kma_eew');
  final jianRaw = raw('jian', 'kma-eew');

  test(
    'KMA WHEWS captured warning and named max area survive real dispatch',
    () async {
      final service = WhewsService(apiToken: 'fixture-token');
      addTearDown(service.dispose);
      final delivery = service.onUnifiedEvent.first;
      service.handleMessageForTesting({
        'source': 'kma_eew',
        'md5': 'fixture-2021007178',
        'Data': whewsRaw,
      });
      final event = await delivery.timeout(const Duration(seconds: 3));
      expect(event.eventId, '2021007178');
      expect(event.source, 'kmaEew');
      expect(event.maxIntensity, isNot('-'));
      expect(event.isWarn, isTrue);
      expect(event.reportedMaxIntensityAreas, ['제주']);
      expect(event.warnArea, isEmpty);
      expect(event.sourcePayload?['maxIntensityArea'], ['제주']);
      final presentation = UnifiedEventPresentation.fromEvent(event);
      expect(presentation.detailText, '最大烈度相关地区：济州');
      expect(presentation.secondaryText, contains('0km'));

      final handoff = UnifiedQuakeData.fromMap(
        jsonDecode(jsonEncode(event.toMap())) as Map<String, dynamic>,
      );
      expect(handoff.isWarn, isTrue);
      expect(handoff.reportedMaxIntensityAreas, ['제주']);
      final oldMap = event.toMap()..remove('reportedMaxIntensityAreas');
      expect(
        UnifiedQuakeData.fromMap(oldMap).reportedMaxIntensityAreas,
        isEmpty,
      );
    },
  );

  test(
    'KMA Jian names-only max area does not create ranked warning polygons',
    () {
      final event = QuakeEventAdapter.convertJian('kma-eew', jianRaw)!;
      expect(event.eventId, '2021007178');
      expect(event.reportedMaxIntensityAreas, ['제주']);
      expect(event.warnArea, isEmpty);
      expect(event.copyWith(isSnapshot: true).reportedMaxIntensityAreas, [
        '제주',
      ]);
      expect(
        UnifiedQuakeData.fromMap(event.toMap()).reportedMaxIntensityAreas,
        ['제주'],
      );
    },
  );

  test('KMA WHEWS explicit false is preserved and missing flag falls back', () {
    UnifiedQuakeData adapt(Map<String, dynamic> values) =>
        QuakeEventAdapter.convertWhews('kma_eew', values)!;
    final highIntensity = {...whewsRaw, 'intensity': 'Ⅶ', 'maxMMI': 7};
    expect(adapt({...highIntensity, 'isWarn': false}).isWarn, isFalse);
    expect(adapt({...highIntensity}..remove('isWarn')).isWarn, isTrue);
    expect(adapt({...whewsRaw}..remove('isWarn')).isWarn, isFalse);
  });

  for (final native in [false, true]) {
    test(
      'KMA area-only correction keeps one event/report (native=$native)',
      () async {
        SharedPreferences.setMockInitialValues({});
        final first = QuakeEventAdapter.convertWhews(
          'kma_eew',
          whewsRaw,
        )!.copyWith(reportTime: DateTime(2021, 12, 14, 7, 19, 22));
        final second = first.copyWith(
          reportedMaxIntensityAreas: const ['제주', '전북'],
        );
        final now = QuakeTime.unifiedInstantUtc(first)
            .add(const Duration(seconds: 15));
        final provider = QuakeProvider(
          startCatalogServices: false,
          nativeUnifiedEvents: native,
          eewClock: () => now,
        );
        addTearDown(provider.dispose);
        await provider.eewHistoryReadyForTest;
        provider.handleUnifiedEventForTest(first, suppressEffects: true);
        provider.handleUnifiedEventForTest(second, suppressEffects: true);
        expect(provider.unifiedEvents.single.reportedMaxIntensityAreas, [
          '제주',
          '전북',
        ]);
        expect(provider.eewHistory.single.reports, hasLength(1));
        expect(
          provider.eewHistory.single.reports.single.reportedMaxIntensityAreas,
          ['제주', '전북'],
        );
        if (!native) {
          final background = BackgroundEventProcessor(
            sourceInfoMagFilters: {},
            eewClock: () => now,
          );
          expect(background.process(first).event?.reportedMaxIntensityAreas, [
            '제주',
          ]);
          expect(background.process(second).event?.reportedMaxIntensityAreas, [
            '제주',
            '전북',
          ]);
        }
      },
    );
  }
}
