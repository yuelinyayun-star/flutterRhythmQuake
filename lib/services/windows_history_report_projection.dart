import '../models/jma_lpgm_bulletin.dart';
import '../models/quake_message.dart';
import '../models/source_payload.dart';
import '../models/unified_quake_data.dart';

/// Bind a strict CWA/CEA/GlobalQuake/JMA EEW history DTO already projected and verified by Rust.
/// This layer only adapts Dart model instances and OS-local DateTime.
UnifiedQuakeData bindWindowsHistoryReport(Map<String, dynamic> dto) {
  DateTime? clock(String? value) {
    if (value == null) return null;
    final result = DateTime.tryParse(value);
    if (result == null || result.toIso8601String() != value) {
      throw const FormatException('Saved report summary mismatch');
    }
    return result;
  }

  double? optionalDouble(String key) => (dto[key] as num?)?.toDouble();
  return UnifiedQuakeData(
    source: dto['source'] as String,
    origin: dto['origin'] as int,
    eventId: dto['eventId'] as String,
    isEew: dto['isEew'] as bool,
    timeZone: dto['timeZone'] as int,
    titleText: dto['titleText'] as String,
    reportNumText: dto['reportNumText'] as String,
    savedKmaEewProduct: switch (dto['kmaEewProduct']) {
      'earlyWarning' => KmaEewProduct.earlyWarning,
      'rapidReport' => KmaEewProduct.rapidReport,
      _ => null,
    },
    useShindo: dto['useShindo'] as bool,
    maxIntensity: dto['maxIntensity'] as String,
    displayEstimatedIntensity: dto['displayEstimatedIntensity'] as String?,
    displayEstimateResolved: dto['displayEstimateResolved'] as bool? ?? false,
    className: dto['className'] as String,
    hypocenter: dto['hypocenter'] as String,
    originTime: clock(dto['originTime'] as String?),
    reportTime: clock(dto['reportTime'] as String?),
    magnitude: (dto['magnitude'] as num).toDouble(),
    depth: (dto['depth'] as num).toDouble(),
    depthText: dto['depthText'] as String,
    lat: optionalDouble('lat'),
    lng: optionalDouble('lng'),
    isWarn: dto['isWarn'] as bool,
    isFinal: dto['isFinal'] as bool,
    isCanceled: dto['isCanceled'] as bool,
    isAssumption: dto['isAssumption'] as bool,
    warnArea: dto['warnArea'] as String,
    reportedMaxIntensityAreas: List.unmodifiable(
      (dto['reportedMaxIntensityAreas'] as List? ?? const []).cast<String>(),
    ),
    apiTypeLabel: dto['apiTypeLabel'] as String,
    nodalPlane1: dto['nodalPlane1'] as String?,
    nodalPlane2: dto['nodalPlane2'] as String?,
    centroidDepth: optionalDouble('centroidDepth'),
    isJmaLpgm: dto['isJmaLpgm'] as bool,
    jmaLpgmBulletin: dto['jmaLpgmBulletin'] is Map
        ? JmaLpgmBulletin.fromMap(Map<String, dynamic>.from(dto['jmaLpgmBulletin'] as Map))
        : null,
    rawEvent: dto['rawEvent'] is Map
        ? _bindGlobalQuakeRawEvent(
            Map<String, dynamic>.from(dto['rawEvent'] as Map),
            clock,
          )
        : null,
    arrivedAt: clock(dto['arrivedAt'] as String?),
    isHistory: dto['isHistory'] as bool,
    isSnapshot: dto['isSnapshot'] as bool,
    hasReportSequence: dto['hasReportSequence'] as bool,
    useSourceTimeForExpiry: dto['useSourceTimeForExpiry'] as bool,
    sourcePayload: dto['sourcePayload'] == null
        ? null
        : snapshotSourcePayload(Map<String, dynamic>.from(dto['sourcePayload'] as Map)),
  );
}

QuakeMessage _bindGlobalQuakeRawEvent(
  Map<String, dynamic> dto,
  DateTime? Function(String?) clock,
) => QuakeMessage(
  eventId: dto['eventId'] as String,
  source: QuakeSourceType.usgs,
  location: dto['location'] as String,
  magnitude: (dto['magnitude'] as num).toDouble(),
  latitude: (dto['latitude'] as num).toDouble(),
  longitude: (dto['longitude'] as num).toDouble(),
  depth: (dto['depth'] as num).toDouble(),
  originTime: clock(dto['originTime'] as String)!,
  isTest: dto['isTest'] as bool,
  maxIntensity: dto['maxIntensity'] as int?,
  isTsunamiWarning: dto['isTsunamiWarning'] as bool,
  tsunamiWarning: dto['tsunamiWarning'] as String?,
  isHistory: dto['isHistory'] as bool,
  jmaShindo: dto['jmaShindo'] as String?,
  reviewType: dto['reviewType'] as String?,
  infoTypeName: dto['infoTypeName'] as String?,
  verify: dto['verify'] as String?,
  isInfoEvent: dto['isInfoEvent'] as bool,
  reportNumber: dto['reportNumber'] as int?,
  reportTime: clock(dto['reportTime'] as String?),
  timeZone: dto['timeZone'] as int?,
  province: dto['province'] as String?,
  nodalPlane1: dto['nodalPlane1'] as String?,
  nodalPlane2: dto['nodalPlane2'] as String?,
  centroidDepth: (dto['centroidDepth'] as num?)?.toDouble(),
  isWarn: dto['isWarn'] as bool,
  isFinal: dto['isFinal'] as bool,
  isCanceled: dto['isCanceled'] as bool,
  isAssumption: dto['isAssumption'] as bool,
  reportNumText: dto['reportNumText'] as String?,
  apiTypeLabel: dto['apiTypeLabel'] as String?,
  usgsDetailUrl: dto['usgsDetailUrl'] as String?,
  usgsProductTypes: dto['usgsProductTypes'] as String?,
  usgsUpdated: dto['usgsUpdated'] as int?,
);
