import 'package:flutter/foundation.dart';
import 'package:flutterrhythmquake/mobile/state/mobile_feed.dart';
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

