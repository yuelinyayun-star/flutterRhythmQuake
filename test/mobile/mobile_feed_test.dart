import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutterrhythmquake/mobile/state/mobile_feed.dart';
import 'package:flutterrhythmquake/mobile/state/mobile_feed_models.dart';
import 'package:flutterrhythmquake/models/eew_event_group.dart';
import 'package:flutterrhythmquake/models/jma_tsunami_list.dart';
import 'package:flutterrhythmquake/models/quake_message.dart';
import 'package:flutterrhythmquake/models/unified_quake_data.dart';

class FakeSource extends ChangeNotifier implements MobileFeedSource {
  final catalog = ValueNotifier(0);
  @override
  final ValueNotifier<List<JmaTsunamiListGroup>> jmaTsunami = ValueNotifier(
    const [],
  );
  @override
  final ValueNotifier<List<JmaTsunamiListGroup>> internationalTsunami =
      ValueNotifier(const []);
  @override
  List<UnifiedQuakeData> liveEvents = const [];
  @override
  Map<String, List<QuakeMessage>> catalogBySource = const {};
  @override
  Set<String> sourceFilter = {'jmaEqlist'};
  @override
  List<EewEventGroup> eewHistory = const [];

  @override
  Listenable get liveChanges => this;
  @override
  Listenable get catalogChanges => catalog;
  void tick() => notifyListeners();
}

UnifiedQuakeData eew(
  String id, {
  bool warn = false,
  bool canceled = false,
  int minute = 0,
}) => UnifiedQuakeData(
  source: 'jmaEew',
  origin: 1,
  eventId: id,
  isEew: true,
  timeZone: 9,
  titleText: 'EEW',
  reportNumText: '1',
  useShindo: true,
  maxIntensity: '4',
  className: 'yellow',
  hypocenter: 'X',
  originTime: DateTime(2026, 12, 21, 10, minute),
  isWarn: warn,
  isCanceled: canceled,
);

UnifiedQuakeData info(String id, {int minute = 0}) => UnifiedQuakeData(
  source: 'jmaInfo',
  origin: 1,
  eventId: id,
  isEew: false,
  timeZone: 9,
  titleText: '震度速報',
  reportNumText: '',
  useShindo: true,
  maxIntensity: '3',
  className: 'yellow',
  hypocenter: 'Y',
  originTime: DateTime(2026, 12, 21, 10, minute),
);

QuakeMessage catalogItem(String id, QuakeSourceType src, DateTime t) =>
    QuakeMessage(
      source: src,
      eventId: id,
      location: 'Z',
      magnitude: 4,
      latitude: 30,
      longitude: 100,
      depth: 10,
      originTime: t,
    );

JmaTsunamiListGroup tsunami(String key, String grade, {bool pinned = true}) =>
    JmaTsunamiListGroup.fromMap({
      'key': key,
      'grade': grade,
      'pinned': pinned,
      'label': grade,
      'caption': '',
      'className': 'red',
      'reportTime': '2026-12-21T10:30:00+09:00',
      'headline': 'Tsunami',
      'regionCount': 1,
      'rows': const [],
    });

void main() {
  late FakeSource source;
  setUp(() => source = FakeSource());

  group('ActiveAlertsModel', () {
    test('only EEW and active tsunami warnings, most severe first', () {
      source.liveEvents = [
        eew('a'),
        info('i'),
        eew('b', warn: true),
        eew('c', canceled: true),
      ];
      source.jmaTsunami.value = [
        tsunami('t1', 'watch'),
        tsunami('t2', 'majorWarning'),
        tsunami('t3', 'forecast'),
        tsunami('t4', 'warning', pinned: false),
      ];
      final model = ActiveAlertsModel(source);
      expect(model.items.map((a) => a.key), [
        'eew:jmaEew:b',
        'tsunami:t2',
        'eew:jmaEew:a',
        'tsunami:t1',
        'eew:jmaEew:c',
      ]);
      expect(model.topLevel, AlertLevel.critical);
    });

    test('ignores provider ticks that do not change alerts', () {
      final a = eew('a');
      source.liveEvents = [a, info('i')];
      final model = ActiveAlertsModel(source);
      var notified = 0;
      model.addListener(() => notified++);

      source.liveEvents = [a, info('i2')]; // info change only
      source.tick();
      source.catalog.value++;
      expect(notified, 0);

      source.liveEvents = [eew('a'), info('i2')]; // new EEW revision
      source.tick();
      expect(notified, 1);
    });
  });

  group('ReportFeedModel', () {
    test('merges catalog, info, tsunami and ended EEW newest first', () {
      final now = DateTime(2026, 12, 21, 12);
      source.liveEvents = [info('i', minute: 40), eew('live')];
      source.catalogBySource = {
        'cencEqlist': [
          catalogItem('c1', QuakeSourceType.cenc, DateTime(2026, 12, 21, 9)),
        ],
        'usgsEqlist': [
          catalogItem('u1', QuakeSourceType.usgs, DateTime(2026, 12, 20, 1)),
        ],
      };
      source.jmaTsunami.value = [
        tsunami('t', 'warning'),
        tsunami('s', 'stationForecast'),
      ];
      source.eewHistory = [
        EewEventGroup(
          eventId: 'old',
          reports: [eew('old', minute: 5)],
          firstArrivedAt: now.subtract(const Duration(hours: 1)),
        ),
        EewEventGroup(
          eventId: 'live',
          reports: [eew('live')],
          firstArrivedAt: now,
        ),
        EewEventGroup(
          eventId: 'stale',
          reports: [eew('stale')],
          firstArrivedAt: now.subtract(const Duration(days: 3)),
        ),
      ];
      final model = ReportFeedModel(source, clock: () => now);
      expect(model.items.map((r) => r.key), [
        'info:jmaInfo:i', // 10:40 JST
        'tsunami:t', // 10:30 JST
        'eew:jmaEew:old', // 10:05 JST
        'catalog:cenc:c1', // 09:00 CST = 10:00 JST
        'catalog:usgs:u1',
      ]);
      expect(model.buckets, [
        'eew',
        'info',
        'tsunami',
        'cencEqlist',
        'usgsEqlist',
      ]);
    });

    test('unread counts new reports, EEW updates do not rebuild list', () {
      source.liveEvents = [eew('a')];
      final model = ReportFeedModel(source);
      var notified = 0;
      model.addListener(() => notified++);
      expect(model.unread.value, 0);

      source.liveEvents = [eew('a', warn: true)];
      source.tick();
      expect(notified, 0);

      source.catalogBySource = {
        'jmaEqlist': [
          catalogItem('j1', QuakeSourceType.jma_fan, DateTime(2026, 12, 21)),
        ],
      };
      source.catalog.value++;
      expect(notified, 1);
      expect(model.unread.value, 1);
      model.markAllSeen();
      expect(model.unread.value, 0);
    });
  });

  test('parseReportInstant handles offsets and wall clocks', () {
    expect(
      parseReportInstant('2026-12-21T10:00:00+09:00', 8),
      DateTime.utc(2026, 12, 21, 1),
    );
    expect(
      parseReportInstant('2026/12/21 10:00:00', 9),
      DateTime.utc(2026, 12, 21, 1),
    );
  });
}
