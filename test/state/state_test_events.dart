import 'package:flutterrhythmquake/models/unified_quake_data.dart';

final testNow = DateTime.utc(2026, 12, 21, 12);

UnifiedQuakeData testEew(
  String source,
  String id, {
  int secondsAgo = 0,
  bool warn = false,
  bool canceled = false,
  String report = '1',
  double magnitude = 5,
  bool history = false,
}) => UnifiedQuakeData(
  source: source,
  origin: 0,
  eventId: id,
  isEew: true,
  timeZone: 0,
  titleText: '',
  reportNumText: report,
  useShindo: true,
  maxIntensity: '4',
  className: '',
  hypocenter: 'test',
  originTime: testNow.subtract(Duration(seconds: secondsAgo + 5)),
  arrivedAt: testNow.subtract(Duration(seconds: secondsAgo)),
  magnitude: magnitude,
  depth: 10,
  lat: 35,
  lng: 139,
  isWarn: warn,
  isCanceled: canceled,
  isHistory: history,
);

UnifiedQuakeData testInfo(
  String source,
  String id, {
  String title = '',
  String? issueType,
  String? product,
  String? review,
  bool canceled = false,
  int secondsAgo = 0,
  String report = '',
  String maxIntensity = '3',
}) => UnifiedQuakeData(
  source: source,
  origin: 0,
  eventId: id,
  isEew: false,
  timeZone: 0,
  titleText: title,
  reportNumText: report,
  useShindo: true,
  maxIntensity: maxIntensity,
  className: '',
  hypocenter: 'test',
  originTime: testNow.subtract(Duration(seconds: secondsAgo + 60)),
  reportTime: testNow.subtract(Duration(seconds: secondsAgo)),
  arrivedAt: testNow.subtract(Duration(seconds: secondsAgo)),
  isCanceled: canceled,
  sourcePayload: {
    if (issueType != null) 'issue': {'type': issueType},
    if (product != null) 'product': product,
    if (review != null) 'review': review,
  },
);
