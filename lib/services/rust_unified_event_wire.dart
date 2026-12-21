import 'dart:typed_data';

import '../core/utils/eew_event_identity.dart';
import '../core/utils/quake_time.dart';
import '../models/unified_quake_data.dart';
import '../models/quake_message.dart';

/// Lossless serde JSON representation shared by native and browser transports.
Object unifiedEventWireNumber(double value) {
  if (value.isFinite) return value;
  final bytes = ByteData(8)..setFloat64(0, value, Endian.little);
  final low = bytes
      .getUint32(0, Endian.little)
      .toRadixString(16)
      .padLeft(8, '0');
  final high = bytes.getUint32(4, Endian.little).toRadixString(16);
  return {'\$rqF64': high + low};
}

Map<String, dynamic> encodeUnifiedEvent(UnifiedQuakeData e, int token) {
  return {
    '\u0024token': token,
    'source': e.source,
    'origin': e.origin,
    'eventId': e.eventId,
    'isEew': e.isEew,
    'timeZone': e.timeZone,
    'titleText': e.titleText,
    'reportNumText': e.reportNumText,
    if (e.isEew && e.source == 'kmaEew') ...{
      '\$kmaWireProduct':
          (e.sourcePayload?['Data'] is Map
                  ? (e.sourcePayload!['Data'] as Map)['infoTypeName']
                  : e.sourcePayload?['infoTypeName'])
              ?.toString(),
      '\$kmaSavedProduct': e.storedKmaEewProduct?.name,
      if (!e.isCanceled)
        if (e.sourcePayload?['detailOriginalBase64'] case final String raw)
          if (raw.length <= 65536) '\$kmaOriginalDetailBase64': raw,
    },
    'useShindo': e.useShindo,
    'maxIntensity': e.maxIntensity,
    'className': e.className,
    'hypocenter': e.hypocenter,
    'originTime': e.originTime?.toIso8601String(),
    if (!e.isEew &&
        ((e.useShindo &&
                (e.source == 'jmaEqlist' || e.source == 'p2pJmaEqlist')) ||
            (!e.useShindo && e.source == 'cencEqlist')) &&
        e.originTime != null)
      '\$originLocalOffsetUs': QuakeTime.unifiedInstantUtc(e)
          .toLocal()
          .timeZoneOffset
          .inMicroseconds,
    'reportTime': e.reportTime?.toIso8601String(),
    'magnitude': unifiedEventWireNumber(e.magnitude),
    'depth': unifiedEventWireNumber(e.depth),
    'depthText': e.depthText,
    'lat': e.lat == null ? null : unifiedEventWireNumber(e.lat!),
    'lng': e.lng == null ? null : unifiedEventWireNumber(e.lng!),
    'isWarn': e.isWarn,
    'isFinal': e.isFinal,
    'isCanceled': e.isCanceled,
    'isAssumption': e.isAssumption,
    'warnArea': e.warnArea,
    if (e.source == 'kmaEew')
      'reportedMaxIntensityAreas': e.reportedMaxIntensityAreas,
    'apiTypeLabel': e.apiTypeLabel,
    'nodalPlane1': e.nodalPlane1,
    'nodalPlane2': e.nodalPlane2,
    'centroidDepth': e.centroidDepth == null
        ? null
        : unifiedEventWireNumber(e.centroidDepth!),
    'momentTensor': e.momentTensor?.toMap(),
    'cmtMetadata': e.cmtMetadata?.toMap(),
    'volcanoEvent': e.volcanoEvent?.toMap(),
    '\u0024volcanoInstants': e.volcanoEvent == null
        ? null
        : [
            e.volcanoEvent!.reportTime?.microsecondsSinceEpoch,
            e.volcanoEvent!.targetTime?.microsecondsSinceEpoch,
            e.volcanoEvent!.windTime?.microsecondsSinceEpoch,
            for (final window in e.volcanoEvent!.ashfallWindows)
              [
                window.startTime?.microsecondsSinceEpoch,
                window.endTime?.microsecondsSinceEpoch,
              ],
          ],
    'isJmaLpgm': e.isJmaLpgm,
    'jmaLpgmBulletin': e.jmaLpgmBulletin == null
        ? null
        : {
            'eventId': e.jmaLpgmBulletin!.eventId,
            'serial': e.jmaLpgmBulletin!.serial,
            'signature': e.jmaLpgmBulletin!.signature,
            'hasRegions': e.jmaLpgmBulletin!.regions.isNotEmpty,
            'originEpochUs': e.jmaLpgmBulletin!.originTime
                ?.toUtc()
                .microsecondsSinceEpoch,
            'freshnessEpochUs': e.jmaLpgmBulletin!.freshnessTime
                ?.toUtc()
                .microsecondsSinceEpoch,
            'lat': e.jmaLpgmBulletin!.latitude,
            'lng': e.jmaLpgmBulletin!.longitude,
            'magnitude': e.jmaLpgmBulletin!.magnitude,
            'depth': e.jmaLpgmBulletin!.depthKm,
          },
    'arrivedAt': e.arrivedAt?.toIso8601String(),
    'isHistory': e.isHistory,
    'isSnapshot': e.isSnapshot,
    'hasReportSequence': e.hasReportSequence,
    'displayEstimateResolved': e.displayEstimateResolved,
    'displayEstimatedIntensity': e.displayEstimatedIntensity,
    'useSourceTimeForExpiry': e.useSourceTimeForExpiry,
    // Only these original source scalars enter admission policy; original
    // reports/rawEvent remain attached to their existing read-only views.
    'sourcePayload': {
      'eventId': ?jianCeaWireEventId(e),
      if (e.source == 'sasmex') ...{
        'severity': e.sourcePayload?['severity'] is String
            ? e.sourcePayload!['severity']
            : null,
        for (final key in const ['region', 'place', 'location'])
          key: e.sourcePayload?[key]?.toString(),
      },
      if (e.apiTypeLabel == 'Jian Project')
        'infoTypeName': e.sourcePayload?['infoTypeName'],
      if (e.source == 'kmaEew')
        'frameEpochMs': e.sourcePayload?['frameEpochMs'],
      if (e.source == 'ceaEew' && e.apiTypeLabel == 'Jian Project') ...{
        'isTraining': e.sourcePayload?['isTraining'],
        'isWarn': e.sourcePayload?['isWarn'],
        'isCancel': e.sourcePayload?['isCancel'],
        'cancel': e.sourcePayload?['cancel'],
      },
    },
    '\u0024payloadAbsent': e.sourcePayload == null,
    '\u0024replaySessionId': e.replaySessionId,
    '\u0024replayOffsetUs': e.replayClockOffset.inMicroseconds,
  };
}

UnifiedQuakeData decodeUnifiedEventView(
  Map row,
  Map<int, UnifiedQuakeData> pool,
) {
  final base = pool[row['base']]!;
  final refs = row['inherit'] as Map;
  UnifiedQuakeData from(String field) =>
      refs.containsKey(field) ? pool[refs[field]]! : base;
  // The native actor stamps an already-loaded history view. Use its
  // exact fields and retain the original payload, not a new Dart report.
  final replay = row['savedReplay'] as Map?;
  final view = base.copyWith(
    eventId: replay?['eventId'] as String? ?? from('eventId').eventId,
    replaySessionId: replay?['session'] as String?,
    replayClockOffset: replay == null
        ? null
        : Duration(microseconds: replay['offsetUs'] as int),
    isHistory: replay?['isHistory'] as bool?,
    isSnapshot: replay?['isSnapshot'] as bool?,
    titleText: from('titleText').titleText,
    reportNumText: from('reportNumText').reportNumText,
    hypocenter: from('hypocenter').hypocenter,
    lat: from('lat').lat,
    lng: from('lng').lng,
    depth: from('depth').depth,
    depthText: from('depthText').depthText,
    magnitude: from('magnitude').magnitude,
    maxIntensity: from('maxIntensity').maxIntensity,
    className: from('className').className,
    warnArea: from('warnArea').warnArea,
    apiTypeLabel:
        replay?['apiTypeLabel'] as String? ?? from('apiTypeLabel').apiTypeLabel,
    centroidDepth: from('centroidDepth').centroidDepth,
    momentTensor: from('momentTensor').momentTensor,
    cmtMetadata: from('cmtMetadata').cmtMetadata,
    volcanoEvent: from('volcanoEvent').volcanoEvent,
    arrivedAt: row['arrivalUs'] == null
        ? null
        : DateTime.fromMicrosecondsSinceEpoch(
            row['arrivalUs'] as int,
            isUtc: row['arrivalUtc'] as bool,
          ),
  );
  return view;
}

/// Catalog rows use exact product metadata but no admission or sorting rules.
Map<String, dynamic> encodeCatalogEvent(QuakeMessage e, int token) => {
  '\u0024token': token,
  'eventId': e.eventId,
  '\u0024quakeSource': e.source.name,
  'lat': unifiedEventWireNumber(e.latitude),
  'lng': unifiedEventWireNumber(e.longitude),
  'apiTypeLabel': e.apiTypeLabel,
  'titleText': e.infoTypeName,
  'hypocenter': e.location,
  'magnitude': unifiedEventWireNumber(e.magnitude),
  'depth': unifiedEventWireNumber(e.depth),
  'originTime': e.originTime.toIso8601String(),
  '\u0024originEpochMs': e.originTime.millisecondsSinceEpoch,
  'reportTime': e.reportTime?.toIso8601String(),
  'timeZone': e.timeZone,
  'reportNumText': e.reportNumText,
  'reviewType': e.reviewType,
  'tsunamiWarning': e.tsunamiWarning,
  'nodalPlane1': e.nodalPlane1,
  'nodalPlane2': e.nodalPlane2,
  'centroidDepth': e.centroidDepth == null
      ? null
      : unifiedEventWireNumber(e.centroidDepth!),
  'momentTensor': e.momentTensor?.toMap(),
  'cmtMetadata': e.cmtMetadata?.toMap(),
  'usgsUpdated': e.usgsUpdated,
  'usgsProductTypes': e.usgsProductTypes,
};
