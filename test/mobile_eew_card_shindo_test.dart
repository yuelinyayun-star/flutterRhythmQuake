import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/models/unified_event_presentation.dart';
import 'package:flutterrhythmquake/services/android_eew_notification.dart';
import 'package:flutterrhythmquake/services/native_eew_shindo.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_presentation.dart';

import 'jma_cancellation_regression_test.dart' show officialReference;

Map<String, dynamic> original(String path) =>
    jsonDecode(File('test/fixtures/$path').readAsStringSync(encoding: utf8))
        as Map<String, dynamic>;

Map<String, Object?> cardAt(UnifiedQuakeData event, double lat, double lng) =>
    MobileEewCardPresentation(event).frame(
      local: mobileEewLocalDisplay(
        event,
        region: NativeEewShindo.region(event.source, lat, lng),
        latitude: lat,
        longitude: lng,
        intensity: 2.7,
      ),
      sCountdown: null,
    );

void main() {
  test('JMA bulletin 35 uses the shared warning title and a single place', () {
    final zip = File(
      'test/fixtures/jma_cancellation_20261016/original_telegrams.zip',
    );
    final raw = ZipDecoder()
        .decodeBytes(zip.readAsBytesSync())
        .files
        .singleWhere(
          (file) => file.name == 'VXSE45_RJTD_20261016123810_35_c337c7.json',
        );
    final event = officialReference(jsonDecode(utf8.decode(raw.content)));
    final card = MobileEewCardPresentation(
      event,
    ).frame(local: (label: '本地预估烈度', value: '—', accent: 0), sCountdown: null);
    expect(event.titleText, '緊急地震速報（地震動予報）');
    expect(event.isWarn, isTrue);
    expect(UnifiedEventPresentation.fromEvent(event).title, '緊急地震速報（警報） 第35報');
    expect(card['title'], '緊急地震速報（警報） 第35報');
    expect(card['place'], '千島列島');
    expect(card, isNot(contains('areas')));
  });

  test('SA, ICL and KMA EEW cards keep concise unified titles and non-Japanese KMA depth', () {
    final reports =
        (jsonDecode(
                  File(
                    'test/fixtures/eew_identity_20261013/reports.original.json',
                  ).readAsStringSync(encoding: utf8),
                )
                as List)
            .cast<Map<String, dynamic>>();
    Map<String, dynamic> row(String api, String source) =>
        reports.singleWhere((r) => r['api'] == api && r['source'] == source)['raw']
            as Map<String, dynamic>;

    final sa = QuakeEventAdapter.convertWhews('sa_eew', row('whews-overseas', 'sa_eew'))!;
    final saCard = MobileEewCardPresentation(sa).frame(
      local: (label: '本地预估烈度', value: '—', accent: 0),
      sCountdown: null,
    );
    final saNotif = AndroidEewNotification.frame(sa, latitude: null, longitude: null);
    expect(saCard['title'], '美国ShakeAlert地震预警 第1報');
    expect(saNotif['title'], '美国ShakeAlert地震预警 第1報');

    final icl = QuakeEventAdapter.convertChinaEewIcl(row('jian-icl', 'icl'))!;
    final iclCard = MobileEewCardPresentation(icl).frame(
      local: (label: '本地预估烈度', value: '—', accent: 0),
      sCountdown: null,
    );
    final iclNotif = AndroidEewNotification.frame(icl, latitude: null, longitude: null);
    expect(iclCard['title'], '高新减灾所地震预警 第4报');
    expect(iclNotif['title'], '高新减灾所地震预警 第4报');
    expect(iclCard['maximumLabel'], '预估最大烈度');

    final kma = QuakeEventAdapter.convertWhews('kma_eew', row('whews-overseas', 'kma_eew'))!;
    final kmaUnified = UnifiedEventPresentation.fromEvent(kma);
    final kmaCard = MobileEewCardPresentation(kma).frame(
      local: (label: '本地预估烈度', value: '—', accent: 0),
      sCountdown: null,
    );
    final kmaNotif = AndroidEewNotification.frame(kma, latitude: null, longitude: null);
    expect(kma.titleText, '韩国气象厅地震预警');
    expect(kma.depthText, '深度: 0km');
    expect(kmaUnified.title, '韩国气象厅地震预警 第1報');
    expect(kmaUnified.secondaryText, isNot(contains('ごく浅い')));
    expect(kmaUnified.secondaryText, isNot(contains('深さ')));
    expect(kmaCard['title'], '韩国气象厅地震预警 第1報');
    expect(kmaCard['depth'], '0km');
    expect(kmaNotif['title'], '韩国气象厅地震预警 第1報');
    expect(kmaNotif['parameters'], 'M5.3  ·  0km');
  });

  test('the GlobalQuake float keeps solution quality out of the depth row', () {
    final replay = original('global_quake/captured_report_only_20261018.json');
    final event = UnifiedQuakeData.fromMap(
      (replay['reports'] as List)[9] as Map<String, dynamic>,
    );
    expect(event.depthText, contains('质量'));

    final frame = MobileEewCardPresentation(
      event,
    ).frame(local: (label: '本地预估烈度', value: '—', accent: 0), sCountdown: null);
    expect(frame['depth'], '10km');
  });

  test(
    'the float marks estimated maximum grades and displays minutes and seconds',
    () {
      final cwaRaw =
          original(
                'source_estimation/cwa_1150075_prediction_reference.json',
              )['sourcePayload']
              as Map<String, dynamic>;
      final cwa = QuakeEventAdapter.convertJian('cwa-eew', cwaRaw)!;
      final jian = original('jian/all.json');
      final ceaRaw =
          (jian['source：cea'] as Map)['Data'] as Map<String, dynamic>;
      final cea = QuakeEventAdapter.convertJian('cea', ceaRaw)!;

      for (final (event, label) in [(cwa, '预估最大震度'), (cea, '预估最大烈度')]) {
        final frame = MobileEewCardPresentation(event).frame(
          local: (label: '本地预估烈度', value: '—', accent: 0),
          sCountdown: 75,
        );
        expect(frame['maximumLabel'], label);
        expect(frame['countdown'], '01:15');
      }
    },
  );

  group(
    'native mobile EEW local display',
    skip: !NativeEewShindo.supported,
    () {
      test(
        'CWA selects the local town and preserves the regional fallback',
        () {
          final raw = original('history_replay/cwa_1150074.rqreplay');
          final report = (raw['reports'] as List).first as Map;
          final event = QuakeEventAdapter.convert(
            'cwaEew',
            report['sourcePayload'] as Map<String, dynamic>,
            0,
          )!;

          final inside = cardAt(event, 25.033, 121.5654);
          expect(inside['localLabel'], '本地预估震度');
          expect(inside['local'], '1');
          expect(inside['maximum'], '4');
          expect(inside['maximumLabel'], '最大震度');

          for (final (lat, lng) in [(35.6762, 139.6503), (24.4, 119.5)]) {
            final outside = cardAt(event, lat, lng);
            expect(outside['localLabel'], '本地预估烈度');
            expect(outside['local'], '3');
          }
        },
      );

      test(
        'JMA uses ordinary source prediction and keeps missing PLUM blank',
        () {
          final raw = original(
            'jma_plum_20261106/jian_documented_non_plum.json',
          );
          final event = QuakeEventAdapter.convertJian(
            'jma-eew',
            raw['Data'] as Map<String, dynamic>,
          )!;
          final inside = cardAt(event, 35.6762, 139.6503);
          expect(inside['localLabel'], '本地预估震度');
          expect(inside['local'], '0');
          expect(cardAt(event, 25.033, 121.5654)['localLabel'], '本地预估烈度');

          final plum = QuakeEventAdapter.convertWhews(
            'jma_eew',
            original('jma_plum_20261106/whews_report_05.json'),
          )!;
          final noAreaGrade = cardAt(plum, 37.4, 140.4);
          expect(noAreaGrade['localLabel'], '本地预估震度');
          expect(noAreaGrade['local'], '—');
        },
      );
    },
  );
}
