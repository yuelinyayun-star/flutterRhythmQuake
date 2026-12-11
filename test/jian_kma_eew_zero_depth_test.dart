import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/models/unified_event_presentation.dart';
import 'package:flutterrhythmquake/services/android_eew_notification.dart';
import 'package:flutterrhythmquake/services/quake_event_adapter.dart';
import 'package:flutterrhythmquake/widgets/ui/mobile_eew_card_presentation.dart';

void main() {
  final capture = jsonDecode(
    File('test/fixtures/jian/all.json').readAsStringSync(encoding: utf8),
  ) as Map;
  Map<String, dynamic> original(String type) => Map<String, dynamic>.from(
    (capture['source：$type'] as Map)['Data'] as Map,
  );

  test('captured Jian KMA EEW keeps reported zero in unified UI', () {
    final raw = original('kma-eew');
    expect(raw['id'], '2021007178');
    expect(raw['depth'], 0);

    final event = QuakeEventAdapter.convertJian('kma-eew', raw)!;
    expect((event.source, event.isEew), ('kmaEew', true));
    expect(event.depth, 0);
    expect(event.depthText, '深度: 0km');
    expect(event.sourcePayload?['depth'], 0);
    expect(
      UnifiedEventPresentation.fromEvent(event).secondaryText,
      contains('0km'),
    );
    expect(
      MobileEewCardPresentation(event).frame(
        local: (label: '本地预估烈度', value: '—', accent: 0),
        sCountdown: null,
      )['depth'],
      '0km',
    );
    expect(
      AndroidEewNotification.frame(
        event,
        latitude: null,
        longitude: null,
      )['parameters'],
      endsWith('0km'),
    );
  });

  test('Jian KMA history and absent EEW depth still mean unknown', () {
    final history = original('kma');
    expect(history['depth'], 0);
    expect(QuakeEventAdapter.convertJian('kma', history)!.depth, -1);

    final withoutDepth = original('kma-eew')..remove('depth');
    expect(QuakeEventAdapter.convertJian('kma-eew', withoutDepth)!.depth, -1);

    final positiveDepth = original('kma-eew')..['depth'] = 12;
    expect(QuakeEventAdapter.convertJian('kma-eew', positiveDepth)!.depth, 12);
  });
}
