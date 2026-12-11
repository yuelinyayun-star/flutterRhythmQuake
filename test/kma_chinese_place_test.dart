import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/unified_event_presentation.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';
import 'package:flutterrhythmquake/services/android_eew_notification.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/utils/kma_location.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_presentation.dart';

void main() {
  test(
    'KMA archive preserves raw data but displays original PEWS Chinese detail',
    () {
      final bytes = File(
        'server/kma_pews_relay/test_fixtures/kma_2026011364.original.le',
      ).readAsBytesSync();
      final raw = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final event = UnifiedQuakeData.fromMap({
        'source': 'kmaEew',
        'eventId': '2026011364',
        'isEew': true,
        'hypocenter': raw['info_ko'],
        'lat': 36.52,
        'lng': 127.96,
        'magnitude': 3.7,
        'reportedMaxIntensityAreas': ['경북', 'unknown region'],
        'sourcePayload': {'detailOriginalBase64': base64Encode(bytes)},
      });
      final saved = UnifiedQuakeData.fromMap(event.toMap());
      expect(saved.hypocenter, raw['info_ko']);
      expect(saved.sourcePayload?['detailOriginalBase64'], base64Encode(bytes));
      expect(saved.displayHypocenter, '韩国 庆尚北道 尚州市 北西 22km (地区)');
      final card = MobileEewCardPresentation(saved)
          .frame(local: (label: '', value: '-', accent: 0), sCountdown: null);
      expect(card['place'], saved.displayHypocenter);
      expect(
        AndroidEewNotification.frame(
          saved,
          latitude: null,
          longitude: null,
        )['place'],
        saved.displayHypocenter,
      );
      expect(
        UnifiedEventPresentation.fromEvent(saved).detailText,
        '最大烈度相关地区：庆尚北道',
      );
      expect(saved.reportedMaxIntensityAreas, ['경북', 'unknown region']);
    },
  );

  test(
    'raw captured Jian and WHEWS Jeju reports retain the source Chinese place',
    () {
      final rows = jsonDecode(
        File('test/fixtures/eew_identity_20261013/reports.original.json')
            .readAsStringSync(),
      ) as List;
      final jian = QuakeEventAdapter.convertJian(
        'kma-eew',
        (rows[27] as Map)['raw'] as Map<String, dynamic>,
      )!;
      final whews = QuakeEventAdapter.convertWhews(
        'kma_eew',
        (rows[36] as Map)['raw'] as Map<String, dynamic>,
      )!;
      for (final event in [jian, whews]) {
        expect(event.displayHypocenter, '济州近海岛屿');
        expect(
          UnifiedEventPresentation.fromEvent(event).detailText,
          '最大烈度相关地区：济州',
        );
      }
    },
  );

  test(
    'old reports without localized detail only show verified region or unknown',
    () {
      expect(kmaChineseDisplayLocation('경상북도', null, null), '庆尚北道');
      expect(kmaChineseDisplayLocation('좌표없음', null, null), '震源未知');
      expect(
        kmaChineseDisplayLocation(
          '韓國 慶尚北道',
          null,
          null,
          originalDetailBase64: '!',
        ),
        '韩国 庆尚北道',
      );
      expect(
        kmaChineseDisplayLocation('경북 상주시 북서쪽 22km 지역', 36.52, 127.96),
        isNot(matches(r'[가-힣]')),
      );
      expect(kmaChineseDisplayAreas(['전남광주', '충북', '未映射', '없는지역']), [
        '全罗南道、光州',
        '忠清北道',
        '未映射',
      ]);
    },
  );
}
