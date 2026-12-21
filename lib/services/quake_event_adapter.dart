import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../models/source_payload.dart';
import '../models/jma_lpgm_bulletin.dart';
import 'native_jma_eew.dart';
import 'sources/native_icl_product_stub.dart'
    if (dart.library.io) 'sources/native_icl_product_io.dart';
import '../models/unified_quake_data.dart';
import 'sources/jma_lpgm_api_adapter.dart';
import 'sources/native_jma_cmt_list.dart'
    if (dart.library.io) 'sources/native_jma_cmt_list_io.dart';
import 'sources/wolfx_policy_portable.dart'
    if (dart.library.io) 'sources/wolfx_policy_io.dart' as wolfx;
import '../models/usgs_shakemap.dart';
import '../models/usgs_dyfi.dart';
import '../models/cmt_moment_tensor.dart';
import '../models/cmt_solution_metadata.dart';
import '../models/quake_message.dart';
import '../models/catalog_information_title.dart';
import '../models/whews_catalog.dart';
import '../models/jian_sources.dart';
import '../utils/catalog_location.dart';
import '../utils/cwa_location.dart';
import '../models/volcano_event_data.dart';
import '../core/intensity_calculator.dart';
import '../core/intensity_class.dart';
import '../core/cwa_intensity_prediction.dart';
import '../core/cwa_report_intensities.dart';
import '../core/utils/jma_seis_int_loc.dart';
import '../core/utils/quake_time.dart';
import '../utils/kma_location.dart';

class QuakeEventAdapter {
  static const _originWolfx = 0;
  static const _originFan = 1;
  static const _originP2p = 2;
  static const _originWhews = 3;

  QuakeEventAdapter._();

  /// Presentation of an existing catalogue row, never a new feed delivery.
  /// Keep the original row (including product references) and source clocks.
  static UnifiedQuakeData catalogInfo(QuakeMessage event, String source) {
    final zone = event.timeZone ?? QuakeTime.wallClockOffsetHours(event.source);
    final useShindo = const {
      QuakeSourceType.wolfx,
      QuakeSourceType.p2p,
      QuakeSourceType.jma_fan,
      QuakeSourceType.cwa,
    }.contains(event.source);
    final intensity = useShindo
        ? event.jmaShindo ?? '-'
        : event.maxIntensity?.toString() ?? '-';
    return UnifiedQuakeData(
      source: source,
      origin: -2,
      eventId: event.eventId,
      isEew: false,
      timeZone: zone,
      titleText: catalogInformationTitle(event),
      reportNumText:
          event.reportNumText ??
          (event.reportNumber != null
              ? '第${event.reportNumber}报'
              : ''),
      useShindo: useShindo,
      maxIntensity: intensity,
      className: _setClassName(intensity, useShindo, event.isCanceled),
      hypocenter: event.source == QuakeSourceType.cwa
          ? cwaDisplayLocation(event.location)
          : event.source == QuakeSourceType.kma_eq
          ? kmaDisplayLocation(event.location, event.latitude, event.longitude)
          : event.location,
      originTime: event.originTime,
      reportTime: event.reportTime,
      magnitude: event.magnitude,
      depth: event.depth,
      depthText: _formatDepthText(
        event.depth,
        zone,
        japanese: const {
          QuakeSourceType.wolfx,
          QuakeSourceType.p2p,
          QuakeSourceType.jma_fan,
          QuakeSourceType.jmaCmt,
          QuakeSourceType.fnetCmt,
          QuakeSourceType.hinetAquaCmt,
        }.contains(event.source),
      ),
      lat: event.latitude,
      lng: event.longitude,
      isFinal: event.isFinal,
      isCanceled: event.isCanceled,
      isAssumption: event.isAssumption,
      apiTypeLabel: event.apiTypeLabel ?? '',
      nodalPlane1: event.nodalPlane1,
      nodalPlane2: event.nodalPlane2,
      centroidDepth: event.centroidDepth,
      momentTensor: event.momentTensor,
      cmtMetadata: event.cmtMetadata,
      rawEvent: event,
      isHistory: true,
      hasReportSequence:
          event.reportNumber != null ||
          (event.reportNumText?.isNotEmpty ?? false),
    );
  }

  /// A product has its own display identity but stays bound to its USGS row.
  /// It never enters earthquake admission, notifications or source-slot dedupe.
  static UnifiedQuakeData shakeMapInfo(UsgsShakeMapFrame frame) {
    final product = frame.product;
    final intensity = product.maxMmi;
    return catalogInfo(frame.event, 'usgsShakeMap').copyWith(
      titleText: 'USGS ShakeMap 烈度速报',
      reportNumText: product.version.isEmpty ? '' : '第${product.version}版',
      maxIntensity: intensity?.toString() ?? '未知',
      className: intensity == null ? 'gray' : intensityClassName(intensity),
      reportTime: product.updated,
      hasReportSequence: false,
      apiTypeLabel: 'USGS',
    );
  }

  static UnifiedQuakeData dyfiInfo(UsgsDyfiFrame frame) {
    final product = frame.product;
    return catalogInfo(frame.event, 'usgsDyfi').copyWith(
      titleText: 'USGS DYFI 公众体感报告',
      reportNumText: '',
      maxIntensity: product.maxCdiText,
      className: product.maxCdi == null
          ? 'gray'
          : intensityClassName(product.maxCdi!),
      reportTime: product.updated,
      hasReportSequence: false,
      apiTypeLabel: 'USGS-DYFI',
      sourcePayload: product.original,
    );
  }

  static const jianOrigin = 4;
  static const jianIclOrigin = 5;
  static const chinaEewIclOrigin = 6;

  static UnifiedQuakeData? convertChinaEewIcl(
    Map<String, dynamic> raw, {
    bool isSnapshot = false,
    bool nativeProduct = false,
  }) {
    final id = _stringValue(raw['eventId']);
    final revision = _parseInt(raw['updates']);
    final lat = _catalogNumber(raw['latitude']);
    final lng = _catalogNumber(raw['longitude']);
    final magnitude = _catalogNumber(raw['magnitude']);
    final originTime = _parseTime(raw['shockTime'] ?? raw['startAt'], 8);
    if (id == null || revision == null || magnitude == null || originTime == null ||
        !(nativeProduct
            ? NativeIclProduct.admit(revision, lat, lng, 7)
            : revision >= 1 && hasCatalogCoordinates(lat, lng))) {
      return null;
    }
    final depth = _catalogNumber(raw['depth']) ?? -1.0;
    final intensity = _iclIntensity(
      raw,
      magnitude: magnitude,
      depth: depth,
      allowEstimate: !isSnapshot,
      nativeProduct: nativeProduct,
    );
    final intensityText = intensity.value?.toStringAsFixed(1) ?? '-';
    return UnifiedQuakeData(
      source: 'iclEew',
      origin: chinaEewIclOrigin,
      eventId: id,
      isEew: true,
      timeZone: 8,
      titleText: '成都高新减灾研究所地震预警',
      reportNumText: intensity.estimated ? '第$revision报（烈度估算）' : '第$revision报',
      useShindo: false,
      maxIntensity: intensityText,
      className: _setClassName(intensityText, false, false),
      hypocenter:
          _stringValue(raw['placeName']) ??
          _stringValue(raw['epicenter']) ??
          '',
      originTime: originTime,
      reportTime: _parseTime(raw['updateTime'] ?? raw['updateAt'], 8),
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, 8),
      lat: lat,
      lng: lng,
      isWarn: nativeProduct
          ? NativeIclProduct.intensity(2, intensity.value, null) == 1
          : intensity.value != null && intensity.value! >= 6.5,
      apiTypeLabel: 'China_EEW_ICL',
      isSnapshot: isSnapshot,
      useSourceTimeForExpiry: true,
      arrivedAt: DateTime.now(),
      sourcePayload: snapshotSourcePayload(raw),
    );
  }

  /// Dedicated ICL socket. Accept only the fields used by KA's ICL EEW
  /// contract; unknown frames remain visible in DEBUG, not as alerts.
  static UnifiedQuakeData? convertJianIcl(
    Map<String, dynamic> frame, {bool nativeProduct = false}
  ) {
    final type = frame['type']?.toString();
    final kind = nativeProduct ? NativeIclProduct.kind(type) : 0;
    final snapshot = nativeProduct ? kind == 2 : type == 'all';
    final sourceFrame = snapshot
        ? frame['source：icl'] ?? frame['source:icl']
        : frame;
    if (sourceFrame is! Map) return null;
    if (nativeProduct
        ? kind == 0
        : type != null &&
          type.isNotEmpty &&
          type != 'icl' &&
          type != 'iclEew' &&
          type != 'update' &&
          type != 'all') {
      return null;
    }
    final body = sourceFrame['Data'] ?? sourceFrame['data'] ?? sourceFrame;
    if (body is! Map) return null;
    final raw = Map<String, dynamic>.from(body);
    final id = _stringValue(raw['eventId']);
    final revision = _parseInt(raw['updates']);
    final lat = _catalogNumber(raw['latitude']);
    final lng = _catalogNumber(raw['longitude']);
    final magnitude = _catalogNumber(raw['magnitude']);
    final originTime = _parseTime(raw['shockTime'] ?? raw['startAt'], 8);
    if (id == null || id.isEmpty || revision == null || magnitude == null || originTime == null ||
        !(nativeProduct
            ? NativeIclProduct.admit(revision, lat, lng, 7)
            : revision >= 1 && hasCatalogCoordinates(lat, lng))) {
      return null;
    }
    final depth = _catalogNumber(raw['depth']) ?? -1.0;
    final intensity = _iclIntensity(
      raw,
      magnitude: magnitude,
      depth: depth,
      allowEstimate: !snapshot,
      nativeProduct: nativeProduct,
    );
    final intensityText = intensity.value?.toStringAsFixed(1) ?? '-';
    final location =
        _stringValue(raw['placeName']) ?? _stringValue(raw['epicenter']) ?? '';
    final reportTime = _parseTime(raw['updateTime'] ?? raw['updateAt'], 8);
    return UnifiedQuakeData(
      source: 'iclEew',
      origin: jianIclOrigin,
      eventId: id,
      isEew: true,
      timeZone: 8,
      titleText: '成都高新减灾研究所地震预警',
      reportNumText: intensity.estimated ? '第$revision报（烈度估算）' : '第$revision报',
      useShindo: false,
      maxIntensity: intensityText,
      className: _setClassName(intensityText, false, false),
      hypocenter: location,
      originTime: originTime,
      reportTime: reportTime,
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, 8),
      lat: lat,
      lng: lng,
      isWarn: nativeProduct
          ? NativeIclProduct.intensity(2, intensity.value, null) == 1
          : intensity.value != null && intensity.value! >= 6.5,
      apiTypeLabel: 'Jian_ICL',
      isSnapshot: snapshot,
      useSourceTimeForExpiry: true,
      arrivedAt: DateTime.now(),
      sourcePayload: snapshotSourcePayload(raw),
    );
  }

  static ({double? value, bool estimated}) _iclIntensity(
    Map<String, dynamic> raw, {
    required double magnitude,
    required double depth,
    required bool allowEstimate,
    bool nativeProduct = false,
  }) {
    var value = parseReportedIntensity(raw['epiIntensity']);
    if (value == null && raw['counties'] is List) {
      for (final county in (raw['counties'] as List).whereType<Map>()) {
        final candidate = parseReportedIntensity(county['intensity']);
        if (candidate == null) continue;
        if (nativeProduct) {
          value = NativeIclProduct.intensity(0, value, candidate);
        } else if (value == null || candidate > value) {
          value = candidate;
        }
      }
    }
    if (value != null) return (value: value, estimated: false);
    if (nativeProduct) {
      final estimate = allowEstimate
          ? NativeIclProduct.intensity(1, magnitude, depth)
          : null;
      return (value: estimate, estimated: estimate != null);
    }
    if (!allowEstimate ||
        !magnitude.isFinite ||
        magnitude <= 0 ||
        !depth.isFinite ||
        depth < 0) {
      return (value: null, estimated: false);
    }
    return (
      value: IntensityCalculator.calcCsisLevel(magnitude, depth, 0).toDouble(),
      estimated: true,
    );
  }

  /// Jian has its own wire contract, but emits the same agency identities as
  /// the other APIs. Never mutate raw data or manufacture a report timestamp.
  static UnifiedQuakeData? convertJian(
    String type,
    Map<String, dynamic> raw, {
    bool isHistory = false,
    bool isSnapshot = false,
    Map<String, dynamic> Function()? projectCatalogClocks,
    Map<String, dynamic> Function()? projectCatalogValues,
    Map<String, dynamic> Function()? projectCatalogIdentity,
    Map<String, dynamic> Function(double, double, bool)? projectCatalogMaxIntensity,
    String Function(double?, double?)? projectCatalogLocation,
    List<String> Function(bool)? projectKmaReportedAreas,
  }) {
    final source = jianEarthquakeSources[type];
    if (source == null) return null;
    final identity = projectCatalogIdentity?.call();
    if (identity != null && !identity.containsKey('accepted')) {
      throw StateError('Native JIAN catalog identity DTO incomplete');
    }
    if (identity == null ? raw['isTraining'] == true : identity['accepted'] != true) return null;
    final id = identity == null
        ? _stringValue(raw['id'])
        : String.fromCharCodes((identity['id'] as List).cast<int>());
    if (id == null || id.isEmpty) return null;
    final eew = jianEewTypes.contains(type);
    final japanese = type == 'jma' || type == 'jma-eew';
    final korean = type == 'kma' || type == 'kma-eew';
    final legacyUseShindo = japanese || type == 'cwa' || type == 'cwa-eew';
    final zone = japanese || korean ? 9 : 8;
    final clocks = projectCatalogClocks?.call();
    if (clocks != null &&
        (!clocks.containsKey('originTime') || !clocks.containsKey('reportTime'))) {
      throw StateError('Native JIAN catalog time DTO incomplete');
    }
    final originTime = clocks == null
        ? _parseTime(raw['originTime'], zone)
        : _materializeWhewsClock(clocks['originTime']);
    final reportTime = clocks == null
        ? _parseTime(raw['reportTime'], zone)
        : _materializeWhewsClock(clocks['reportTime']);
    final canceled = identity == null
        ? raw['isCancel'] == true || raw['infoType'] == '取消'
        : identity['canceled'] as bool;
    final double magnitude, depth;
    final double? lat, lng;
    final bool hasLocation;
    final values = projectCatalogValues?.call();
    if (values == null) {
      magnitude = raw['magnitudeUnknown'] == true
          ? -1.0
          : (_catalogNumber(raw['magnitude']) ?? -1.0);
      final legacyDepth = _catalogNumber(raw['depth']) ?? -1.0;
      depth = type == 'kma' && legacyDepth == 0 ? -1.0 : legacyDepth;
      lat = _catalogNumber(raw['latitude']);
      lng = _catalogNumber(raw['longitude']);
      hasLocation =
          raw['hypocenterUnknown'] != true && hasCatalogCoordinates(lat, lng);
    } else {
      if (!const ['magnitude', 'depth', 'latitude', 'longitude', 'hasLocation']
          .every(values.containsKey)) {
        throw StateError('Native JIAN catalog value DTO incomplete');
      }
      magnitude = (values['magnitude'] as num).toDouble();
      depth = (values['depth'] as num).toDouble();
      lat = (values['latitude'] as num?)?.toDouble();
      lng = (values['longitude'] as num?)?.toDouble();
      hasLocation = values['hasLocation'] as bool;
    }
    final String location;
    if (projectCatalogLocation != null) {
      location = projectCatalogLocation(lat, lng);
    } else {
      final originalLocation = _stringValue(raw['placeName']) ?? '';
      location = korean
        ? (_stringValue(raw['placename_zh']) ??
              kmaDisplayLocation(originalLocation, lat, lng))
        : type == 'cwa'
        ? cwaDisplayLocation(originalLocation)
        : japanese
        ? originalLocation
        : catalogDisplayLocation(originalLocation, lat, lng);
    }
    final intensityProjection = projectCatalogMaxIntensity?.call(magnitude, depth, canceled);
    final bool useShindo;
    final String intensity, intensityClass;
    if (intensityProjection == null) {
      useShindo = legacyUseShindo;
      final intensityValue = raw['intensity'] ?? raw['maxMMI'];
      final reportedIntensity =
          parseReportedIntensity(intensityValue) ??
          (eew && !useShindo ? parseReportedIntensity(raw['maxMMI']) : null);
      final legacyIntensity = useShindo
          ? _normalizeJmaShindo(_stringValue(intensityValue))
          : reportedIntensity?.toString() ??
                (eew ? '-' : _whewsFallbackIntensity(magnitude, depth));
      intensity = canceled ? '-' : legacyIntensity;
      intensityClass = _setClassName(legacyIntensity, useShindo, canceled);
    } else {
      useShindo = intensityProjection['useShindo'] as bool;
      intensity = String.fromCharCodes((intensityProjection['label'] as List).cast<int>());
      intensityClass = intensityProjection['class'] as String;
    }
    final serial = identity != null ? null : type == 'kma-eew'
        ? _positiveReportNumber(raw['number']) ??
              _positiveReportNumber(raw['serial'])
        : _parseInt(raw['serial'] ?? raw['number']);
    final review = identity == null ? (_stringValue(raw['infoTypeName']) ?? '') : '';
    final sourceType = jianSourceType(source)!;
    final title = (identity?['title'] as String?) ?? switch (type) {
      'jma-eew' =>
        '緊急地震速報（${canceled
            ? 'キャンセル'
            : raw['isWarn'] == true
            ? '警報'
            : '予報'}）',
      'jma' => _stringValue(raw['title']) ?? '地震情報',
      'cwa-eew' => '中央氣象署 地震預警',
      'cwa' => '中央氣象署 地震報告',
      'cea' || 'cea-pr' => '中国地震预警网地震预警',
      'kma-eew' => '韩国气象厅地震预警',
      'sa' => 'ShakeAlert Earthquake Early Warning',
      'cenc' => '中国地震台网地震信息',
      _ => '${sourceType.displayName}地震信息',
    };
    final observedLpgm = type == 'jma'
        ? JmaLpgmApiAdapter.parse(
            raw,
            (raw['telegram'] ?? raw['telegramType'] ?? '').toString(),
          )
        : null;
    final areaData = raw[eew ? 'warnArea' : 'intensityAreas'];
    final areas = <Map<String, dynamic>>[];
    if (areaData is List) {
      for (final area in areaData.whereType<Map>()) {
        final name = _stringValue(area['name']);
        final value = _stringValue(area['intensityTo'] ?? area['intensity']);
        if (name == null || value == null) continue;
        areas.add({
          'name': name,
          'intensity': value,
          'className': _setClassName(value, true, false),
        });
      }
    }
    return UnifiedQuakeData(
      source: observedLpgm != null ? 'jmaLpgm' : source,
      origin: jianOrigin,
      eventId: observedLpgm?.eventId ?? id,
      isEew: eew,
      timeZone: zone,
      titleText: title,
      reportNumText: identity != null
          ? String.fromCharCodes((identity['badge'] as List).cast<int>())
          : type == 'cenc'
          ? review
          : type == 'jma'
          ? _whewsJmaReportText(
              raw,
              canceled ? '取消' : _stringValue(raw['infoType']) ?? '',
            )
          : serial == null
          ? (eew ? '' : whewsCatalogReportText(raw))
          : '第$serial報${raw['isFinal'] == true ? '（最終）' : ''}',
      useShindo: useShindo,
      maxIntensity: intensity,
      className: intensityClass,
      hypocenter: projectCatalogLocation == null && raw['hypocenterUnknown'] == true
          ? '' : location,
      originTime: originTime,
      reportTime: reportTime,
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, zone, japanese: japanese),
      lat: hasLocation ? lat : null,
      lng: hasLocation ? lng : null,
      isWarn: (identity?['warn'] as bool?) ?? (raw['isWarn'] == true),
      isFinal: (identity?['final'] as bool?) ?? (raw['isFinal'] == true),
      isCanceled: canceled,
      isAssumption: type == 'jma-eew'
          ? NativeJmaEew.isPlum(
              source: source,
              isEew: eew,
              isAssumption: false,
              wireIsPlum: raw['isPLUM'] == true,
            )
          : raw['isPLUM'] == true,
      warnArea: canceled
          ? ''
          : type == 'cwa'
          ? CwaReportIntensities.toWarnArea(raw)
          : areas.isEmpty
          ? ''
          : jsonEncode(areas),
      reportedMaxIntensityAreas: projectKmaReportedAreas != null
          ? projectKmaReportedAreas(canceled)
          : type == 'kma-eew' && !canceled
            ? UnifiedQuakeData.parseReportedMaxIntensityAreas(raw['maxIntensityArea'])
            : const [],
      apiTypeLabel: 'Jian Project',
      isJmaLpgm: observedLpgm != null,
      jmaLpgmBulletin: observedLpgm,
      isHistory: isHistory,
      isSnapshot: isSnapshot,
      // Jian SA exposes number=1 for every revision, not an increasing sequence.
      // Preserve that display number while accepting ordered live body changes.
      hasReportSequence: identity == null
          ? serial != null && type != 'sa'
          : identity['hasSequence'] as bool,
      useSourceTimeForExpiry: true,
      sourcePayload: snapshotSourcePayload(raw),
    );
  }

  static String _apiTypeLabel(String source, int origin) {
    if (origin == _originWhews) return 'WHEWS';
    switch (source) {
      case 'jmaEew':
        return origin == 0
            ? 'Wolfx'
            : origin == 2
            ? 'NIED'
            : 'FAN';
      case 'cwaEew':
        return origin == 0 ? 'Wolfx' : 'FAN';
      case 'ceaEew':
        return origin == 0 ? 'Wolfx' : 'FAN';
      case 'scEew':
        return origin == 0 ? 'Wolfx' : 'FAN';
      case 'fjEew':
        return origin == 0 ? 'Wolfx' : 'FAN';
      case 'cqEew':
        return origin == 0 ? 'Wolfx' : 'FAN';
      case 'kmaEew':
        return 'FAN';
      case 'gqEew':
        return 'P2PQ';
      case 'jmaEqlist':
        return 'P2PQ';
      case 'cwaEqlist':
        return origin == 0 ? 'TREM' : 'FAN';
      case 'cencEqlist':
        return origin == 0 ? 'Wolfx' : 'FAN';
      case 'kmaEqlist':
        return 'FAN';
      case 'usgsEqlist':
        return origin == 0 ? 'USGS' : 'FAN';
      case 'fssnEqlist':
        return 'FAN';
      case 'fssnCmt':
        return 'FAN';
      case 'cencCmt':
        return 'CENC';
      case 'usgsCmt':
        return 'USGS';
      case 'jmaCmt':
        return 'JMA';
      case 'fnetCmt':
        return 'F-net';
      case 'hinetAquaCmt':
        return 'Hi-net';
      case 'hko':
        return 'FAN';
      case 'emsc':
        return origin == 0 ? 'EMSC' : 'FAN';
      case 'bcsf':
        return 'FAN';
      case 'gfz':
        return 'FAN';
      case 'usp':
        return 'FAN';
      case 'geonet':
        return origin == _originWhews ? 'WHEWS' : 'FAN';
      case 'sa':
        return 'FAN';
      case 'ningxia':
      case 'guangxi':
      case 'shanxi':
      case 'beijing':
      case 'yunnan':
        return 'FAN';
      default:
        return '';
    }
  }

  static UnifiedQuakeData? convert(
    String source,
    Map<String, dynamic> data,
    int origin, {
    String? p2pWarnArea,
    (String, String)? p2pMaximum,
    (String, double, double, double?, double?)? p2pQuakeFields,
    (String, DateTime?, DateTime?)? p2pClock,
    String? p2pTitle,
    bool? jmaCmtCandidateForTest,
  }) {
    final payload = snapshotSourcePayload(data);
    final UnifiedQuakeData? result;
    switch (source) {
      case 'jmaEew':
        result = _jmaEew(source, data, origin);
        break;
      case 'cwaEew':
        result = _cwaEew(source, data, origin);
        break;
      case 'ceaEew':
        result = _ceaEew(source, data, origin);
        break;
      case 'scEew':
        result = _scEew(source, data, origin);
        break;
      case 'cqEew':
        result = _cqEew(source, data, origin);
        break;
      case 'fjEew':
        result = _fjEew(source, data, origin);
        break;
      case 'kmaEew':
        result = _kmaEew(source, data, origin);
        break;
      case 'sa':
        result = _sa(source, data, origin);
        break;
      case 'jmaEqlist':
        result = origin == _originP2p &&
                (p2pWarnArea != null || p2pMaximum != null || p2pQuakeFields != null || p2pClock != null || p2pTitle != null)
            ? _p2pJmaEqlist(
                source, data,
                p2pWarnArea: p2pWarnArea,
                p2pMaximum: p2pMaximum,
                p2pQuakeFields: p2pQuakeFields,
                p2pClock: p2pClock,
                p2pTitle: p2pTitle,
              )
            : _jmaEqlist(source, data, origin);
        break;
      case 'cwaEqlist':
        result = _cwaEqlist(source, data, origin);
        break;
      case 'cencEqlist':
        result = _cencEqlist(source, data, origin);
        break;
      case 'kmaEqlist':
        result = _kmaEqlist(source, data, origin);
        break;
      case 'usgsEqlist':
        result = _usgsEqlist(source, data, origin);
        break;
      case 'fssnEqlist':
        result = _fssnEqlist(source, data, origin);
        break;
      case 'hko':
        result = _hko(source, data, origin);
        break;
      case 'emsc':
        result = _emsc(source, data, origin);
        break;
      case 'bcsf':
        result = _bcsf(source, data, origin);
        break;
      case 'gfz':
        result = _gfz(source, data, origin);
        break;
      case 'usp':
        result = _usp(source, data, origin);
        break;
      case 'geonet':
        result = _geonet(source, data, origin);
        break;
      case 'ningxia':
        result = _ningxia(source, data, origin);
        break;
      case 'guangxi':
        result = _guangxi(source, data, origin);
        break;
      case 'shanxi':
        result = _shanxi(source, data, origin);
        break;
      case 'beijing':
        result = _beijing(source, data, origin);
        break;
      case 'yunnan':
        result = _yunnan(source, data, origin);
        break;
      case 'fssnCmt':
        result = _fssnCmt(source, data, origin);
        break;
      case 'cencCmt':
        result = _cencCmt(source, data, origin);
        break;
      case 'usgsCmt':
        result = _usgsCmt(source, data, origin);
        break;
      case 'jmaCmt':
        final selected = jmaCmtCandidateForTest ?? NativeJmaCmtList.selectedByBuild;
        result = selected && NativeJmaCmtList.supported
            ? _nativeJmaCmt(source, data, origin)
            : _jmaCmt(source, data, origin);
        break;
      case 'fnetCmt':
        result = _fnetCmt(source, data, origin);
        break;
      case 'hinetAquaCmt':
        result = _hinetAquaCmt(source, data, origin);
        break;
      default:
        // A transport frame without a dedicated adapter is diagnostic input,
        // not a displayable earthquake event. Keep convertUnadapted() for
        // explicit diagnostics/tests, but never manufacture a normal card
        // from an unknown source here.
        result = null;
    }
    if (result == null) return null;
    if (isUnadaptedSourceKey(result.source)) {
      return result.copyWith(sourcePayload: payload);
    }
    final label = _apiTypeLabel(source, origin);
    return result.copyWith(
      apiTypeLabel: label.isEmpty ? result.apiTypeLabel : label,
      sourcePayload: payload,
    );
  }

  /// Converts WHEWS frames into the same logical source slots used by FAN.
  /// The input map is copied; raw values are not rewritten in place.
  static UnifiedQuakeData? convertWhews(
    String source,
    Map<String, dynamic> raw,
  ) {
    final payload = snapshotSourcePayload(raw);
    return _convertWhews(source, raw)?.copyWith(sourcePayload: payload);
  }

  /// Materialize the Rust WHEWS JMA DTO without reinterpreting the wire.
  /// Local DateTime construction stays here for the original OS wall clock.
  static UnifiedQuakeData materializeWhewsJmaReport(
    Map<String, dynamic> projection,
    Map<String, dynamic> original,
  ) {
    final kind = projection['kind'];
    if (kind == 'invalidString') {
      // Preserve the old runtime cast and exception type for a malformed DTO.
      final old = original[projection['field']] as String?;
      throw StateError('Native WHEWS JMA string validation disagreed: $old');
    }
    final zone = projection['timeZone'] as int;
    _requireWhewsCatalogClock(projection);

    String text(String key) =>
        String.fromCharCodes((projection[key] as List).cast<int>());
    double number(String key) {
      final value = projection[key];
      return value is num ? value.toDouble() : double.parse(value as String);
    }

    final originTime = _materializeWhewsClock(projection['originTime']);
    final reportTime = _materializeWhewsClock(projection['reportTime']);
    if (kind == 'invalidDepth') {
      // The old depth label attempted the conversion after both timestamps.
      final old = number('depth').toInt();
      throw StateError('Native WHEWS JMA depth validation disagreed: $old');
    }
    return UnifiedQuakeData(
      source: projection['source'] as String,
      origin: projection['origin'] as int,
      eventId: text('eventId'),
      isEew: projection['isEew'] as bool,
      timeZone: zone,
      titleText: text('titleText'),
      reportNumText: text('reportNumText'),
      useShindo: projection['useShindo'] as bool,
      maxIntensity: text('maxIntensity'),
      className: projection['className'] as String,
      hypocenter: text('hypocenter'),
      originTime: originTime,
      reportTime: reportTime,
      magnitude: number('magnitude'),
      depth: number('depth'),
      depthText: projection['depthText'] as String,
      lat: projection['lat'] == null ? null : number('lat'),
      lng: projection['lng'] == null ? null : number('lng'),
      isWarn: projection['isWarn'] as bool,
      isFinal: projection['isFinal'] as bool,
      isCanceled: projection['isCanceled'] as bool,
      isAssumption: projection['isAssumption'] as bool,
      apiTypeLabel: projection['apiTypeLabel'] as String,
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  /// System calendar and lexical float formatting remain the old host
  /// presentation operations. The place callback executes the Rust FE lookup.
  static UnifiedQuakeData materializeWhewsKmaReport(
    Map<String, dynamic> projection,
    Map<String, dynamic> original, {
    required String Function(double, double, String) lookupPlace,
  }) {
    final zone = projection['timeZone'] as int;
    _requireWhewsCatalogClock(projection);

    String units(Object? value) => String.fromCharCodes((value as List).cast<int>());
    double number(String key) {
      final value = projection[key];
      return value is num ? value.toDouble() : double.parse(value as String);
    }

    final originTime = _materializeWhewsClock(projection['originTime']);
    final reportTime = _materializeWhewsClock(projection['reportTime']);
    final latitude = number('lat');
    final longitude = number('lng');
    final fallback = units(projection['hypocenter']);
    final place = projection['mapLocation'] == true
        ? lookupPlace(latitude, longitude, fallback)
        : fallback;
    if (projection['kind'] == 'invalidDepth') {
      // The old place lookup starts before formatting depth.
      final old = number('depth').toInt();
      throw StateError('Native WHEWS KMA depth validation disagreed: $old');
    }
    final rawLabel = projection['reportedLabel'];
    final intensity = (projection['intensity'] as num?)?.toDouble();
    return UnifiedQuakeData(
      source: projection['source'] as String,
      origin: projection['origin'] as int,
      eventId: units(projection['eventId']),
      isEew: projection['isEew'] as bool,
      timeZone: zone,
      titleText: projection['titleText'] as String,
      reportNumText: projection['reportNumText'] as String,
      useShindo: projection['useShindo'] as bool,
      maxIntensity: rawLabel == null ? intensity?.toString() ?? '-' : units(rawLabel),
      className: projection['className'] as String,
      hypocenter: place,
      originTime: originTime,
      reportTime: reportTime,
      magnitude: number('magnitude'),
      depth: number('depth'),
      depthText: projection['depthText'] as String,
      lat: latitude,
      lng: longitude,
      isWarn: projection['isWarn'] as bool,
      isFinal: projection['isFinal'] as bool,
      isCanceled: projection['isCanceled'] as bool,
      isAssumption: projection['isAssumption'] as bool,
      reportedMaxIntensityAreas: List.unmodifiable(
        (projection['areas'] as List).map(units),
      ),
      apiTypeLabel: projection['apiTypeLabel'] as String,
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  /// WHEWS-only projection. Preserve OS-local date construction and the
  /// lexical warning-area JSON (including source map order) from the old DTO.
  static UnifiedQuakeData materializeWhewsCwaReport(
    Map<String, dynamic> projection,
    Map<String, dynamic> original,
  ) {
    final kind = projection['kind'];
    if (kind == 'invalidString') {
      final old = original[projection['field']] as String?;
      throw StateError('Native WHEWS CWA string validation disagreed: $old');
    }
    final zone = projection['timeZone'] as int;
    _requireWhewsCatalogClock(projection);

    String units(String key) =>
        String.fromCharCodes((projection[key] as List).cast<int>());
    double? number(String key) {
      final value = projection[key];
      if (value == null) return null;
      return value is num ? value.toDouble() : double.parse(value as String);
    }

    final originTime = _materializeWhewsClock(projection['originTime']);
    final reportTime = _materializeWhewsClock(projection['reportTime']);
    if (kind == 'invalidDepth') {
      final old = number('depth')!.toInt();
      throw StateError('Native WHEWS CWA depth validation disagreed: $old');
    }

    final area = switch (projection['warnAreaType']) {
      'text' => original['warnArea'] as String,
      'list' => jsonEncode(original['warnArea'] as List),
      _ => '',
    };
    return UnifiedQuakeData(
      source: projection['source'] as String,
      origin: projection['origin'] as int,
      isEew: projection['isEew'] as bool,
      eventId: units('eventId'),
      timeZone: zone,
      apiTypeLabel: projection['apiTypeLabel'] as String,
      titleText: projection['titleText'] as String,
      reportNumText: units('reportNumText'),
      useShindo: projection['useShindo'] as bool,
      maxIntensity: units('maxIntensity'),
      className: projection['className'] as String,
      hypocenter: units('hypocenter'),
      originTime: originTime,
      reportTime: reportTime,
      magnitude: number('magnitude')!,
      depth: number('depth')!,
      depthText: projection['depthText'] as String,
      lat: number('lat'),
      lng: number('lng'),
      warnArea: area,
      isWarn: projection['isWarn'] as bool,
      isFinal: projection['isFinal'] as bool,
      isCanceled: projection['isCanceled'] as bool,
      isAssumption: projection['isAssumption'] as bool,
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  static UnifiedQuakeData materializeWhewsCeaReport(
    Map<String, dynamic> projection,
    Map<String, dynamic> original,
  ) => _materializeWhewsMmiReport(projection, original, 'CEA');

  static UnifiedQuakeData materializeWhewsSaReport(
    Map<String, dynamic> projection,
    Map<String, dynamic> original,
  ) => _materializeWhewsMmiReport(projection, original, 'ShakeAlert');

  /// Retain the legacy local clock constructor and lexical intensity format.
  static UnifiedQuakeData _materializeWhewsMmiReport(
    Map<String, dynamic> projection,
    Map<String, dynamic> original,
    String feed,
  ) {
    final kind = projection['kind'];
    if (kind == 'invalidUpdates') {
      // ShakeAlert's legacy sequence attempted toInt before parsing clocks.
      final old = (original[projection['field']] as double).toInt();
      throw StateError('Native WHEWS $feed sequence validation disagreed: $old');
    }
    if (kind == 'invalidString') {
      final old = original[projection['field']] as String?;
      throw StateError('Native WHEWS $feed string validation disagreed: $old');
    }
    final zone = projection['timeZone'] as int;
    _requireWhewsCatalogClock(projection);

    final originTime = _materializeWhewsClock(projection['originTime']);
    final reportTime = _materializeWhewsClock(projection['reportTime']);
    String units(String key) =>
        String.fromCharCodes((projection[key] as List).cast<int>());
    double number(String key) {
      final value = projection[key];
      return value is num ? value.toDouble() : double.parse(value as String);
    }

    if (kind == 'invalidDepth') {
      final old = number('depth').toInt();
      throw StateError('Native WHEWS $feed depth validation disagreed: $old');
    }
    final intensity = (projection['intensity'] as num?)?.toDouble();
    return UnifiedQuakeData(
      source: projection['source'] as String,
      origin: projection['origin'] as int,
      eventId: units('eventId'),
      isEew: projection['isEew'] as bool,
      timeZone: zone,
      titleText: projection['titleText'] as String,
      reportNumText: units('reportNumText'),
      useShindo: projection['useShindo'] as bool,
      maxIntensity: intensity?.toString() ?? '-',
      className: projection['className'] as String,
      hypocenter: units('hypocenter'),
      originTime: originTime,
      reportTime: reportTime,
      magnitude: number('magnitude'),
      depth: number('depth'),
      depthText: projection['depthText'] as String,
      lat: number('lat'),
      lng: number('lng'),
      isWarn: projection['isWarn'] as bool,
      isFinal: projection['isFinal'] as bool,
      isCanceled: projection['isCanceled'] as bool,
      isAssumption: projection['isAssumption'] as bool,
      apiTypeLabel: projection['apiTypeLabel'] as String,
      sourcePayload: snapshotSourcePayload(original),
    );
  }



  static UnifiedQuakeData materializeWhewsVolcano(
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
  ) {
    String text(String key) => dto[key] as String;
    double? number(String key) => dto[key] == null
        ? null
        : double.parse(dto[key].toString());
    if (dto['invalidUpdates'] != null) {
      final value = number('invalidUpdates')!.round();
      throw StateError('Native WHEWS volcano revision cast differed: $value');
    }
    _requireWhewsCatalogClock(dto, ['reportTime', 'targetTime', 'windTime']);
    final report = _materializeWhewsClock(dto['reportTime']);
    final target = _materializeWhewsClock(dto['targetTime']);
    final lat = number('latitude');
    final lng = number('longitude');
    final volcano = VolcanoEventData(
      updates: dto['updates'] as int,
      kindCode: text('kindCode'), kindName: text('kindName'),
      infoKind: text('infoKind'), infoTypeName: text('infoTypeName'),
      title: text('title'), volcanoName: text('volcanoName'),
      volcanoCode: text('volcanoCode'), latitude: lat, longitude: lng,
      elevation: number('elevation'), craterName: text('craterName'),
      headline: text('headline'), activity: text('activity'),
      prevention: text('prevention'), nextAdvisory: text('nextAdvisory'),
      plumeDirection: text('plumeDirection'), plumeHeight: number('plumeHeight'),
      plumeHeightSea: number('plumeHeightSea'), observation: text('observation'),
      reportTime: report, targetTime: target, windTime: _materializeWhewsClock(dto['windTime']),
      winds: List.unmodifiable((dto['winds'] as List).cast<Map>().map(VolcanoWindProfile.fromMap)),
      publishingOffice: text('publishingOffice'),
    );
    final located = dto['located'] as bool;
    return UnifiedQuakeData(
      source: 'whews_va', origin: _originWhews, eventId: text('id'),
      isEew: false, timeZone: 9, titleText: '日本气象厅火山情报',
      reportNumText: text('reportNumText'), useShindo: false,
      maxIntensity: '', className: text('className'),
      hypocenter: text('displayLocation'),
      originTime: target ?? report, reportTime: report,
      magnitude: -1, depth: -1, lat: located ? lat : null, lng: located ? lng : null,
      isCanceled: dto['canceled'] as bool, apiTypeLabel: 'WHEWS',
      volcanoEvent: volcano, sourcePayload: snapshotSourcePayload(original),
    );
  }



  static void _requireWhewsCatalogClock(
    Map<String, dynamic> dto, [
    List<String> keys = const ['originTime', 'reportTime'],
  ]) {
    if (!keys.every(dto.containsKey)) {
      throw StateError('Native WHEWS catalog time DTO incomplete');
    }
  }

  static DateTime? _materializeWhewsClock(Object? value) {
    DateTime fromClock(DateTime clock) => DateTime(
      clock.year, clock.month, clock.day, clock.hour, clock.minute,
      clock.second, clock.millisecond, clock.microsecond,
    );

    if (value == null) return null;
    final clock = value as Map<String, dynamic>;
    final epoch = clock['epochMs'] as int?;
    if (epoch != null) {
      return fromClock(DateTime.fromMillisecondsSinceEpoch(
        epoch, isUtc: true,
      ).add(Duration(minutes: clock['sourceMinutes'] as int)));
    }
    final parts = (clock['civil'] as List).cast<int>();
    final make = clock['normalizeUtc'] == true ? DateTime.utc : DateTime.new;
    final date = make(parts[0], parts[1], parts[2], parts[3], parts[4],
        parts[5], parts[6] ~/ 1000, parts[6] % 1000);
    return clock['normalizeUtc'] == true ? fromClock(date) : date;
  }

  static UnifiedQuakeData materializeWhewsGenericCatalog(
    String source,
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
  ) {
    if (!(dto.containsKey('originTime') && dto.containsKey('reportTime'))) {
      throw StateError('Native WHEWS generic catalog time DTO incomplete');
    }

    final depth = (dto['depth'] as num).toDouble();
    final lat = (dto['lat'] as num?)?.toDouble();
    final lng = (dto['lng'] as num?)?.toDouble();
    final located = dto['located'] as bool;
    final rawIntensity = original['maxIntensity'] ?? original['epiIntensity'];
    final reportedRange = parseReportedIntensity(rawIntensity) == null
        ? parseReportedIntensityRange(rawIntensity)
        : null;
    final maxIntensity = reportedRange?.text ?? (dto['maxIntensity'] as String);
    final className = reportedRange != null
        ? _intensityToClassName(reportedRange.upper, useShindo: false)
        : dto['className'] as String;
    return UnifiedQuakeData(
      source: 'whews_$source',
      origin: _originWhews,
      eventId: dto['eventId'] as String,
      isEew: false,
      timeZone: 8,
      titleText:
          dto['title'] as String? ??
          '${whewsCatalogSources['whews_$source']!.displayName}地震信息',
      reportNumText: dto['reportNumText'] as String,
      useShindo: false,
      maxIntensity: maxIntensity,
      className: className,
      hypocenter: catalogDisplayLocation(dto['location'] as String, lat, lng),
      originTime: _materializeWhewsClock(dto['originTime']),
      reportTime:
          _materializeWhewsClock(dto['reportTime']) ??
          _parseFirstValidTime(
            [original['updateTime'], original['createTime'], original['reportTime']],
            8,
          ),
      magnitude: (dto['magnitude'] as num).toDouble(),
      depth: depth,
      depthText: _formatDepthText(depth, 8),
      lat: located ? lat : null,
      lng: located ? lng : null,
      isCanceled: dto['canceled'] as bool,
      apiTypeLabel: 'WHEWS',
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  static UnifiedQuakeData materializeWhewsSpecializedCatalog(
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
  ) {
    double number(String key) {
      final val = dto[key];
      return val is num ? val.toDouble() : double.parse(val as String);
    }

    if (dto['invalidIntensity'] != null) {
      final value = number('invalidIntensity').round();
      throw StateError('Native WHEWS specialized intensity cast differed: $value');
    }
    if (!(dto.containsKey('originTime') && dto.containsKey('reportTime'))) {
      throw StateError('Native WHEWS specialized catalog time DTO incomplete');
    }
    final depth = number('depth');
    return UnifiedQuakeData(
      source: dto['source'] as String,
      origin: _originWhews,
      eventId: dto['eventId'] as String,
      isEew: false,
      timeZone: 8,
      titleText: dto['title'] as String,
      reportNumText: '',
      useShindo: false,
      maxIntensity: dto['maxIntensity'] as String,
      className: dto['className'] as String,
      hypocenter: dto['location'] as String,
      originTime: _materializeWhewsClock(dto['originTime']),
      reportTime:
          _materializeWhewsClock(dto['reportTime']) ??
          _parseFirstValidTime(
            [original['createTime'], original['updateTime'], original['reportTime']],
            8,
          ),
      magnitude: number('magnitude'),
      depth: depth,
      depthText: _formatDepthText(depth, 8, japanese: false),
      lat: number('lat'),
      lng: number('lng'),
      useSourceTimeForExpiry: false,
      apiTypeLabel: 'WHEWS',
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  static UnifiedQuakeData materializeWhewsEarlyEstCatalog(
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
  ) {
    _requireWhewsCatalogClock(dto);
    final depth = (dto['depth'] as num).toDouble();
    final lat = (dto['lat'] as num?)?.toDouble();
    final lng = (dto['lng'] as num?)?.toDouble();
    final located = dto['located'] as bool;
    return UnifiedQuakeData(
      source: 'earlyEst',
      origin: _originWhews,
      eventId: dto['eventId'] as String,
      isEew: false,
      timeZone: 8,
      titleText: '${QuakeSourceType.earlyEst.displayName}地震信息',
      reportNumText: dto['reportNumText'] as String,
      hasReportSequence: dto['hasReportSequence'] as bool,
      useShindo: false,
      maxIntensity: dto['maxIntensity'] as String,
      className: dto['className'] as String,
      hypocenter: catalogDisplayLocation(dto['location'] as String, lat, lng),
      originTime: _materializeWhewsClock(dto['originTime']),
      reportTime:
          _materializeWhewsClock(dto['reportTime']) ??
          _parseFirstValidTime(
            [original['updateTime'], original['createTime'], original['reportTime']],
            8,
          ),
      magnitude: (dto['magnitude'] as num).toDouble(),
      depth: depth,
      depthText: _formatDepthText(depth, 8),
      lat: located ? lat : null,
      lng: located ? lng : null,
      apiTypeLabel: 'WHEWS',
      useSourceTimeForExpiry: true,
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  static UnifiedQuakeData materializeWhewsJmaCatalog(
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
  ) {
    _requireWhewsCatalogClock(dto);
    final reportTime = _materializeWhewsClock(dto['reportTime']);
    final depth = (dto['depth'] as num).toDouble();
    final observed = (dto['observed'] as List).cast<List>();
    return UnifiedQuakeData(
      source: 'jmaEqlist',
      origin: _originWhews,
      eventId: dto['eventId'] as String,
      isEew: false,
      timeZone: 9,
      titleText: dto['title'] as String,
      reportNumText: dto['status'] as String,
      useShindo: true,
      maxIntensity: dto['maxIntensity'] as String,
      className: dto['className'] as String,
      hypocenter: dto['hypocenter'] as String,
      originTime: _materializeWhewsClock(dto['originTime']),
      reportTime: reportTime,
      magnitude: (dto['magnitude'] as num).toDouble(),
      depth: depth,
      depthText: _formatDepthText(depth, 9),
      lat: (dto['lat'] as num?)?.toDouble(),
      lng: (dto['lng'] as num?)?.toDouble(),
      isCanceled: dto['cancel'] as bool,
      warnArea: observed.isEmpty ? '' : jsonEncode([
        for (final row in observed) {
          'name': row[0], 'intensity': row[1], 'className': row[2],
        }
      ]),
      apiTypeLabel: 'WHEWS',
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  static void requireNativeCencDirectoryIdentityAbi() {
    final owner = wolfx.openCatalogue() ??
        (throw StateError('Native CENC directory identity unavailable'));
    try {
      owner.cencEventId(const {}, null, 0, 0);
    } on ArgumentError catch (error) {
      throw StateError('Required native CENC directory identity ABI unavailable: $error');
    } finally {
      owner.close();
    }
  }

  static UnifiedQuakeData materializeWhewsCencCatalog(
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
  ) {
    String text(String key) =>
        String.fromCharCodes((dto[key] as List).cast<int>());
    double number(String key) {
      final value = dto[key];
      return value is num ? value.toDouble() : double.parse(value as String);
    }

    if (dto['invalidIntensity'] != null) {
      final value = number('invalidIntensity').round();
      throw StateError('Native WHEWS CENC intensity cast differed: $value');
    }
    if (dto['invalidReview'] case final String key) {
      final value = original[key] as String?;
      throw StateError('Native WHEWS CENC review cast differed: $value');
    }
    if (dto['invalidTimeArgument'] case final String key) {
      final value = original[key] as String?;
      throw StateError('Native WHEWS CENC time cast differed: $value');
    }
    if (!(dto.containsKey('originTime') && dto.containsKey('reportTime'))) {
      throw StateError('Native WHEWS CENC catalog time DTO incomplete');
    }
    final zone = dto['timeZone'] as int;
    final originTime = _materializeWhewsClock(dto['originTime']);
    final rawReportTime = _materializeWhewsClock(dto['reportTime']);
    final fallbackReportTime = _parseFirstValidTime(
      [
        original['createTime'],
        original['updateTime'],
        original['reportTime'],
        original['ReportTime'],
      ],
      zone,
    );
    final reportTime =
        (rawReportTime == null ||
            (originTime != null &&
                rawReportTime == originTime &&
                fallbackReportTime != null &&
                fallbackReportTime != originTime))
        ? fallbackReportTime
        : rawReportTime;
    final lat = number('lat');
    final lng = number('lng');
    final depth = number('depth');
    final nativeId = text('eventId');
    final idInput = {
      ...original,
      'eventId': original['eventId'] ?? original['id'],
      'originTime': original['originTime'] ?? original['shockTime'],
      'location': original['location'] ?? original['placeName'],
      'magnitude': original['magnitude'] ?? original['mag'],
    };
    final String id;
    if (nativeId.isNotEmpty) {
      id = nativeId;
    } else {
      final owner = wolfx.openCatalogue() ??
          (throw StateError('Native CENC directory identity unavailable'));
      try {
        id = owner.cencEventId(idInput, originTime, lat, lng);
      } finally {
        owner.close();
      }
    }
    return UnifiedQuakeData(
      source: dto['source'] as String,
      origin: dto['origin'] as int,
      timeZone: zone,
      eventId: id,
      isEew: false,
      useShindo: false,
      reportNumText: dto['reportNumText'] as String,
      titleText: dto['titleText'] as String,
      apiTypeLabel: 'WHEWS',
      maxIntensity: text('maxIntensity'),
      className: dto['className'] as String,
      hypocenter: text('hypocenter'),
      originTime: originTime,
      reportTime: reportTime,
      magnitude: number('magnitude'),
      depth: depth,
      depthText: _formatDepthText(depth, zone),
      lat: lat,
      lng: lng,
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  static UnifiedQuakeData materializeWhewsKmaCatalog(
    Map<String, dynamic> dto,
    Map<String, dynamic> original, {
    required String Function(double, double, String) lookupPlace,
  }) {
    final kind = dto['kind'];
    double number(String key) {
      final value = dto[key];
      return value is num ? value.toDouble() : double.parse(value as String);
    }
    if (kind == 'invalidIntensity') {
      final old = number('intensityLevel').round();
      throw StateError('Native WHEWS KMA catalog intensity cast differed: $old');
    }
    if (kind == 'invalidReview') {
      final old = original[dto['field']] as String?;
      throw StateError('Native WHEWS KMA catalog review cast differed: $old');
    }
    final zone = dto['timeZone'] as int;
    String units(String key) =>
        String.fromCharCodes((dto[key] as List).cast<int>());
    final lat = number('lat');
    final lng = number('lng');
    final place = units('hypocenter');
    final location =
        dto['mapLocation'] == true ? lookupPlace(lat, lng, place) : place;
    final depth = number('depth');
    if (kind == 'invalidDepth') {
      final old = depth.toInt();
      throw StateError('Native WHEWS KMA catalog depth cast differed: $old');
    }
    if (!(dto.containsKey('originTime') && dto.containsKey('reportTime'))) {
      throw StateError('Native WHEWS KMA catalog time DTO incomplete');
    }
    return UnifiedQuakeData(
      source: dto['source'] as String,
      origin: dto['origin'] as int,
      timeZone: zone,
      eventId: units('eventId'),
      isEew: dto['isEew'] as bool,
      useShindo: dto['useShindo'] as bool,
      reportNumText: '',
      titleText: dto['titleText'] as String,
      apiTypeLabel: dto['apiTypeLabel'] as String,
      maxIntensity: units('maxIntensity'),
      className: dto['className'] as String,
      hypocenter: location,
      originTime: _materializeWhewsClock(dto['originTime']),
      reportTime:
          _materializeWhewsClock(dto['reportTime']) ??
          _parseFirstValidTime(
            [original['createTime'], original['updateTime'], original['reportTime']],
            8,
          ),
      magnitude: number('magnitude'),
      depth: depth,
      depthText: dto['depthText'] as String,
      lat: lat,
      lng: lng,
      sourcePayload: snapshotSourcePayload(original),
    );
  }

  static UnifiedQuakeData materializeWhewsUsgsCatalog(
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
  ) => _materializeWhewsCatalog(dto, original, cwa: false);

  static UnifiedQuakeData materializeWhewsCwaCatalog(
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
  ) => _materializeWhewsCatalog(dto, original, cwa: true);

  static UnifiedQuakeData _materializeWhewsCatalog(
    Map<String, dynamic> dto,
    Map<String, dynamic> original,
    {required bool cwa}
  ) {
    final kind = dto['kind'];
    if (kind == 'invalidReview') {
      final old = original[dto['field']] as String?;
      throw StateError('Native WHEWS USGS review cast differed: $old');
    }
    if (kind == 'invalidTime') {
      final old = original[dto['field']] as String?;
      throw StateError('Native WHEWS catalog time cast differed: $old');
    }
    if (!(dto.containsKey('originTime') && dto.containsKey('reportTime'))) {
      throw StateError('Native WHEWS catalog time DTO incomplete');
    }
    final zone = dto['timeZone'] as int;
    final originTime = _materializeWhewsClock(dto['originTime']);
    final rawReportTime = _materializeWhewsClock(dto['reportTime']);
    final fallbackReportTime = _parseFirstValidTime(
      [
        original['createTime'],
        original['updateTime'],
        original['reportTime'],
        original['ReportTime'],
      ],
      zone,
    );
    final reportTime =
        (rawReportTime == null ||
            (originTime != null &&
                rawReportTime == originTime &&
                fallbackReportTime != null &&
                fallbackReportTime != originTime))
        ? fallbackReportTime
        : rawReportTime;
    String units(String key) => String.fromCharCodes((dto[key] as List).cast<int>());
    double number(String key) {
      final value = dto[key];
      return value is num ? value.toDouble() : double.parse(value as String);
    }
    final depth = number('depth');
    if (kind == 'invalidDepth') {
      final old = depth.toInt();
      throw StateError('Native WHEWS catalog depth cast differed: $old');
    }
    // Native has chosen all observed rows and their order. Only write the
    // legacy public JSON keys in their fixed lexical order here.
    final observed = (dto['observed'] as List?)?.cast<List>() ?? const [];
    return UnifiedQuakeData(
      source: dto['source'] as String,
      origin: dto['origin'] as int,
      timeZone: zone,
      eventId: units('eventId'),
      isEew: dto['isEew'] as bool,
      useShindo: dto['useShindo'] as bool,
      reportNumText: '',
      warnArea: observed.isEmpty ? '' : jsonEncode([
        for (final row in observed) {
          'name': row[0], 'intensity': row[1], 'rank': row[2], 'kind': row[3],
        },
      ]),
      titleText: dto['titleText'] as String,
      apiTypeLabel: dto['apiTypeLabel'] as String,
      maxIntensity: units('maxIntensity'),
      className: dto['className'] as String,
      hypocenter: units('hypocenter'),
      originTime: originTime,
      reportTime: reportTime,
      magnitude: number('magnitude'),
      depth: depth,
      depthText: dto['depthText'] as String,
      lat: number('lat'),
      lng: number('lng'),
      sourcePayload: snapshotSourcePayload(original),
    );
  }



  static UnifiedQuakeData? _convertWhews(
    String source,
    Map<String, dynamic> raw,
  ) {
    final data = <String, dynamic>{...raw};
    final sourceKey = source.trim().toLowerCase().replaceAll('-', '_');
    data['eventId'] ??= data['id'];
    data['originTime'] ??= data['shockTime'];
    data['reportTime'] = _firstValidTimeCandidate([data['reportTime'], data['updateTime'], data['createTime']], 8);
    data['location'] ??= data['placeName'];
    data['latitude'] ??= data['lat'];
    data['longitude'] ??= data['lng'];
    data['magnitude'] ??= data['mag'];
    data['depth'] ??= data['depthKm'];
    data['maxIntensity'] ??= data['epiIntensity'];
    data['jmaShindo'] ??= data['epiIntensity'];
    data['updates'] ??= data['serial'];
    data['reviewType'] ??= data['infoTypeName'];

    if (sourceKey == 'jma_eew') {
      data['isCancel'] ??= data['cancel'];
      data['isFinal'] ??= data['final'];
      data['isWarn'] ??= data['infoTypeName']?.toString().contains('警報');
      data['MaxIntensity'] ??= data['epiIntensity'];
      data['EventID'] ??= data['id'];
      data['OriginTime'] ??= data['shockTime'];
      data['Magunitude'] ??= data['magnitude'];
      data['Depth'] ??= data['depth'];
      data['Latitude'] ??= data['latitude'];
      data['Longitude'] ??= data['longitude'];
      data['Hypocenter'] ??= data['placeName'];
      data['Serial'] ??= data['updates'];
    }

    switch (sourceKey) {
      case 'jma_eew':
        return convert('jmaEew', data, _originWhews);
      case 'cwa_eew':
        return convert('cwaEew', data, _originWhews);
      case 'cea':
      case 'cea_pr':
        return convert('ceaEew', data, _originWhews);
      case 'kma_eew':
        data['maxIntensity'] ??= data['maxMmi'];
        return convert('kmaEew', data, _originWhews);
      case 'sa_eew':
        data['maxIntensity'] ??= data['maxMmi'];
        return convert('sa', data, _originWhews);
      case 'early_est':
        return _whewsEarlyEstInfo(raw);
      case 'jma':
        return _whewsJmaInfo(data);
      case 'cwa':
        return convert('cwaEqlist', data, _originWhews);
      case 'cenc':
        return convert('cencEqlist', data, _originWhews);
      case 'kma':
        return convert('kmaEqlist', data, _originWhews);
      case 'usgs':
        return convert('usgsEqlist', data, _originWhews);
      case 'emsc':
        return convert('emsc', data, _originWhews);
      case 'hko':
        return convert('hko', data, _originWhews);
      case 'bcsf':
        return convert('bcsf', data, _originWhews);
      case 'gfz':
        return convert('gfz', data, _originWhews);
      case 'usp':
        return convert('usp', data, _originWhews);
      case 'beijing':
        return convert('beijing', data, _originWhews);
      case 'yunnan':
        return convert('yunnan', data, _originWhews);
      case 'ningxia':
        return convert('ningxia', data, _originWhews);
      case 'guangxi':
        return convert('guangxi', data, _originWhews);
      case 'shanxi':
        return convert('shanxi', data, _originWhews);
      case 'va':
        return _whewsVolcanoInfo(data);
      default:
        return _whewsGenericInfo(
          sourceKey,
          data,
        )?.copyWith(sourcePayload: Map<String, dynamic>.unmodifiable(raw));
    }
  }

  // Early-est uses our existing information slot, including catalog filters
  // and history. Its upstream "warning" category does not select EEW UI.
  static UnifiedQuakeData _whewsEarlyEstInfo(Map<String, dynamic> raw) {
    var magnitude = -1.0;
    // Display preference only; retain all three measurements in sourcePayload.
    for (final field in ['Mwp', 'Mwpd', 'mb']) {
      final value = _catalogNumber(raw[field]);
      if (value != null && value >= 0) {
        magnitude = value;
        break;
      }
    }
    final depth = _catalogNumber(raw['depth']) ?? -1.0;
    final lat = _catalogNumber(raw['latitude']);
    final lng = _catalogNumber(raw['longitude']);
    final hasLocation = hasCatalogCoordinates(lat, lng);
    final serial = _parseInt(raw['updates']);
    final hasSequence = serial != null && serial > 0;
    final intensity = _whewsFallbackIntensity(magnitude, depth);
    return UnifiedQuakeData(
      source: 'earlyEst',
      origin: _originWhews,
      eventId: _stringValue(raw['id']) ?? '',
      isEew: false,
      timeZone: 8,
      titleText: '${QuakeSourceType.earlyEst.displayName}地震信息',
      reportNumText: hasSequence ? '第$serial報' : '',
      hasReportSequence: hasSequence,
      useShindo: false,
      maxIntensity: intensity,
      className: _setClassName(intensity, false, false),
      hypocenter: catalogDisplayLocation(
        _stringValue(raw['placeName']) ?? '',
        lat,
        lng,
      ),
      originTime: _parseTime(raw['shockTime'], 8),
      reportTime: _parseTime(raw['createTime'], 8),
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, 8),
      lat: hasLocation ? lat : null,
      lng: hasLocation ? lng : null,
      apiTypeLabel: 'WHEWS',
      useSourceTimeForExpiry: true,
    );
  }

  static UnifiedQuakeData _whewsJmaInfo(Map<String, dynamic> data) {
    final intensityDetails = _parseWhewsJmaIntensities(data['intensities']);
    final rawShindo = _stringValue(data['jmaShindo'] ?? data['maxIntensity']);
    final shindo = _isUnknownJmaShindo(rawShindo)
        ? intensityDetails.maxIntensity
        : rawShindo;
    final normalizedShindo = _normalizeJmaShindo(shindo);
    final rawHypocenter =
        _stringValue(data['location'] ?? data['placeName']) ?? '';
    final hypocenter = _isInvestigatingText(rawHypocenter) ? '' : rawHypocenter;
    final rawLat = _parseDouble(data['latitude']);
    final rawLng = _parseDouble(data['longitude']);
    final hasMapLocation =
        hypocenter.isNotEmpty && _hasValidJmaCoordinates(rawLat, rawLng);
    final magnitude = _validMagnitude(data['magnitude']);
    final depth = _parseJmaDepth(data['depth']);
    final infoTypeName = _stringValue(data['infoTypeName']) ?? '';
    final isCanceled = data['cancel'] == true || infoTypeName == '取消';
    final observedLpgm = JmaLpgmApiAdapter.parse(
      data,
      (data['telegramType'] ?? data['telegram'] ?? '').toString(),
    );

    final reportTime =
        _parseTime(data['createTime'], 9) ??
        _parseTime(data['reportTime'], 9) ??
        _parseTime(data['updateTime'], 9);
    return UnifiedQuakeData(
      source: observedLpgm != null ? 'jmaLpgm' : 'jmaEqlist',
      origin: _originWhews,
      eventId:
          observedLpgm?.eventId ??
          (_stringValue(data['eventId'] ?? data['id']) ?? ''),
      isEew: false,
      timeZone: 9,
      titleText: _stringValue(data['title']) ?? '地震情報',
      reportNumText: _whewsJmaReportText(data, infoTypeName),
      useShindo: true,
      maxIntensity: normalizedShindo,
      className: isCanceled
          ? 'dark-gray'
          : _setClassName(normalizedShindo, true, false),
      hypocenter: hypocenter,
      originTime: _whewsJmaOriginTime(data, reportTime),
      reportTime: reportTime,
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, 9),
      lat: hasMapLocation ? rawLat : null,
      lng: hasMapLocation ? rawLng : null,
      isCanceled: isCanceled,
      warnArea: isCanceled ? '' : intensityDetails.warnArea,
      apiTypeLabel: 'WHEWS',
      isJmaLpgm: observedLpgm != null,
      jmaLpgmBulletin: observedLpgm,
    );
  }

  static DateTime? _whewsJmaOriginTime(
    Map<String, dynamic> data,
    DateTime? reportTime,
  ) {
    final origin =
        _parseTime(data['shockTime'], 9) ?? _parseTime(data['originTime'], 9);
    if (origin != null) return origin;
    if (data['title'] != '震度速報' || reportTime == null) return null;

    // VXSE51 has no Earthquake/OriginTime. Its official Headline describes
    // the observed shaking time; use the report only to resolve year/month.
    final headline = (_stringValue(data['headline']) ?? '').replaceAllMapped(
      RegExp('[０-９]'),
      (match) => String.fromCharCode(match[0]!.codeUnitAt(0) - 0xfee0),
    );
    final match = RegExp(
      r'(\d{1,2})日\s*(\d{1,2})時\s*(\d{1,2})分ころ',
    ).firstMatch(headline);
    if (match == null) return null;
    final day = int.parse(match[1]!);
    final hour = int.parse(match[2]!);
    final minute = int.parse(match[3]!);
    if (day < 1 || day > 31 || hour > 23 || minute > 59) return null;
    for (final month in [reportTime.month, reportTime.month - 1]) {
      final candidate = DateTime(reportTime.year, month, day, hour, minute);
      if (candidate.day != day) continue;
      final age = reportTime.difference(candidate);
      if (!age.isNegative && age <= const Duration(days: 1)) return candidate;
    }
    return null;
  }

  static String _whewsJmaReportText(
    Map<String, dynamic> data,
    String infoTypeName,
  ) {
    // JMA 情报与 EEW 分开：信息不带报次，只保留取消/订正等状态词。
    if (infoTypeName.isEmpty || infoTypeName == '発表') return '';
    return infoTypeName;
  }

  static ({String warnArea, String? maxIntensity}) _parseWhewsJmaIntensities(
    dynamic rawIntensities,
  ) {
    if (rawIntensities is! List) {
      return (warnArea: '', maxIntensity: null);
    }

    final areaIntensities = <String, String>{};
    String? overallMax;

    void keepMax(String name, String? rawIntensity) {
      final normalized = _normalizeJmaShindo(rawIntensity);
      final rank = _jmaShindoRank(normalized);
      if (rank < 0) return;

      if (name.isNotEmpty) {
        final previous = areaIntensities[name];
        if (previous == null || rank > _jmaShindoRank(previous)) {
          areaIntensities[name] = normalized;
        }
      }
      if (overallMax == null || rank > _jmaShindoRank(overallMax!)) {
        overallMax = normalized;
      }
    }

    for (final rawPref in rawIntensities) {
      if (rawPref is! Map) continue;
      final pref = Map<String, dynamic>.from(rawPref);
      final areas = pref['areas'];
      var retainedArea = false;
      if (areas is List) {
        for (final rawArea in areas) {
          if (rawArea is! Map) continue;
          final area = Map<String, dynamic>.from(rawArea);
          final name = _stringValue(area['area'] ?? area['name']) ?? '';
          final intensity =
              _knownJmaShindo(area['maxIntensity']) ??
              _maxJmaIntensityInNode(area);
          if (name.isNotEmpty && intensity != null) {
            keepMax(name, intensity);
            retainedArea = true;
          } else {
            keepMax('', intensity);
          }
        }
      }

      if (!retainedArea) {
        final prefName = _stringValue(pref['pref'] ?? pref['name']) ?? '';
        final prefIntensity =
            _knownJmaShindo(pref['maxIntensity']) ??
            _maxJmaIntensityInNode(pref);
        keepMax(prefName, prefIntensity);
      }
    }

    final items = areaIntensities.entries
        .map(
          (entry) => {
            'name': entry.key,
            'intensity': entry.value,
            'className': _setClassName(entry.value, true, false),
          },
        )
        .toList(growable: false);
    return (
      warnArea: items.isEmpty ? '' : json.encode(items),
      maxIntensity: overallMax,
    );
  }

  static String? _maxJmaIntensityInNode(dynamic node) {
    String? maximum;

    void visit(dynamic value) {
      if (value is Map) {
        for (final key in const ['maxIntensity', 'intensity']) {
          final candidate = _knownJmaShindo(value[key]);
          if (candidate != null &&
              (maximum == null ||
                  _jmaShindoRank(candidate) > _jmaShindoRank(maximum!))) {
            maximum = candidate;
          }
        }
        for (final child in value.values) {
          if (child is Map || child is List) visit(child);
        }
      } else if (value is List) {
        for (final child in value) {
          visit(child);
        }
      }
    }

    visit(node);
    return maximum;
  }

  static String? _knownJmaShindo(dynamic value) {
    final raw = _stringValue(value);
    if (_isUnknownJmaShindo(raw)) return null;
    final normalized = _normalizeJmaShindo(raw);
    return _jmaShindoRank(normalized) >= 0 ? normalized : null;
  }

  static int _jmaShindoRank(String value) {
    return const [
      '0',
      '1',
      '2',
      '3',
      '4',
      '5-',
      '5+',
      '6-',
      '6+',
      '7',
    ].indexOf(_normalizeJmaShindo(value));
  }

  static bool _hasValidJmaCoordinates(double? lat, double? lng) {
    if (lat == null || lng == null || !lat.isFinite || !lng.isFinite) {
      return false;
    }
    if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return false;
    return lat != 0 || lng != 0;
  }

  static double _validMagnitude(dynamic value) {
    final magnitude = _parseDouble(value);
    return magnitude != null && magnitude.isFinite && magnitude > 0
        ? magnitude
        : -1;
  }

  static double _parseJmaDepth(dynamic value) {
    final numeric = _parseDouble(value);
    if (numeric != null && numeric.isFinite && numeric >= 0) return numeric;
    final text = _stringValue(value)?.toLowerCase() ?? '';
    if (text == 'ごく浅い' || text == 'very shallow') return 0;
    return -1;
  }

  static UnifiedQuakeData _whewsVolcanoInfo(Map<String, dynamic> data) {
    String text(String key) => _stringValue(data[key]) ?? '';
    final reportTime = _parseTime(text('reportTime'), 9);
    final targetTime = _parseTime(text('targetTime'), 9);
    final windTime = _parseTime(text('windTime'), 9);
    final latitude = _parseDouble(data['latitude']);
    final longitude = _parseDouble(data['longitude']);
    final winds = <VolcanoWindProfile>[];
    final rawWinds = data['winds'];
    if (rawWinds is List) {
      for (final rawWind in rawWinds) {
        if (rawWind is! Map) continue;
        winds.add(
          VolcanoWindProfile(
            heightFt: _parseDouble(rawWind['heightFt']),
            degree: _parseDouble(rawWind['degree']),
            speedKt: _parseDouble(rawWind['speedKt']),
          ),
        );
      }
    }
    final volcano = VolcanoEventData(
      updates: _parseDouble(data['updates'])?.round() ?? 0,
      kindCode: text('kindCode'),
      kindName: text('kindName'),
      infoKind: text('infoKind'),
      infoTypeName: text('infoTypeName'),
      title: text('title'),
      volcanoName: text('volcanoName'),
      volcanoCode: text('volcanoCode'),
      latitude: latitude,
      longitude: longitude,
      elevation: _parseDouble(data['elevation']),
      craterName: text('craterName'),
      headline: text('headline'),
      activity: text('activity'),
      prevention: text('prevention'),
      nextAdvisory: text('nextAdvisory'),
      plumeDirection: text('plumeDirection'),
      plumeHeight: _parseDouble(data['plumeHeight']),
      plumeHeightSea: _parseDouble(data['plumeHeightSea']),
      observation: text('observation'),
      reportTime: reportTime,
      targetTime: targetTime,
      windTime: windTime,
      winds: List.unmodifiable(winds),
      publishingOffice: text('publishingOffice'),
    );
    final hasMapLocation = volcano.hasMapLocation;
    return UnifiedQuakeData(
      source: 'whews_va',
      origin: _originWhews,
      eventId: text('id'),
      isEew: false,
      timeZone: 9,
      titleText: '日本气象厅火山情报',
      reportNumText: _whewsVolcanoReportText(volcano),
      useShindo: false,
      maxIntensity: '',
      className: _whewsVolcanoClassName(volcano),
      hypocenter: volcano.displayLocation,
      originTime: targetTime ?? reportTime,
      reportTime: reportTime,
      magnitude: -1,
      depth: -1,
      lat: hasMapLocation ? latitude : null,
      lng: hasMapLocation ? longitude : null,
      isCanceled: volcano.isCanceled,
      apiTypeLabel: 'WHEWS',
      volcanoEvent: volcano,
    );
  }

  static String _whewsVolcanoReportText(VolcanoEventData volcano) {
    final kind = volcano.kindName.trim();
    final status = volcano.infoTypeName.trim();
    if (kind.isEmpty) return status;
    if (status.isEmpty || status == '発表') return kind;
    return '$kind $status';
  }

  static String _whewsVolcanoClassName(VolcanoEventData volcano) {
    if (volcano.isCanceled) return 'dark-gray';
    return switch (volcano.kindCode) {
      'VFVO52' => 'red',
      'VFVO50' || 'VFVO54' || 'VFVO55' => 'orange',
      _ => 'yellow',
    };
  }

  @visibleForTesting
  static String whewsCatalogReportText(Map<String, dynamic> data) {
    final raw = _stringValue(data['infoTypeName'])?.trim() ?? '';
    if (raw.isEmpty) return '';
    if (raw == '正式测定' || raw.contains('正式')) return '正式';
    if (raw == '自动测定' || raw.contains('自动')) return '自动';
    final slash = raw.indexOf('/');
    final mode = (slash >= 0 ? raw.substring(0, slash) : raw).toLowerCase();
    return switch (mode) {
      'manual' || 'reviewed' => '正式',
      'automatic' || 'auto' => '自动',
      _ => '',
    };
  }

  static UnifiedQuakeData? _whewsGenericInfo(
    String source,
    Map<String, dynamic> data,
  ) {
    final sourceType = whewsCatalogSources['whews_$source'];
    if (sourceType == null) {
      return null;
    }

    final depth =
        _catalogNumber(data['depth']) ?? _catalogNumber(data['depthKm']) ?? -1;
    final magnitude =
        _catalogNumber(data['magnitude']) ?? _catalogNumber(data['mag']) ?? -1;
    final explicitIntensity = data['maxIntensity'] ?? data['epiIntensity'];
    final reportedIntensity = parseReportedIntensity(explicitIntensity);
    final reportedRange = reportedIntensity == null
        ? parseReportedIntensityRange(explicitIntensity)
        : null;
    final maxIntensity = reportedIntensity != null && reportedIntensity > 0
        ? (reportedIntensity == reportedIntensity.roundToDouble()
              ? reportedIntensity.toInt().toString()
              : reportedIntensity.toString())
        : (reportedRange?.text ?? _whewsFallbackIntensity(magnitude, depth));
    final lat = _catalogNumber(data['latitude']) ?? _catalogNumber(data['lat']);
    final lng =
        _catalogNumber(data['longitude']) ?? _catalogNumber(data['lng']);
    final hasLocation = hasCatalogCoordinates(lat, lng);
    final location =
        _stringValue(data['location']) ?? _stringValue(data['placeName']) ?? '';
    return UnifiedQuakeData(
      source: 'whews_$source',
      origin: _originWhews,
      eventId: _stringValue(data['id']) ?? _stringValue(data['eventId']) ?? '',
      isEew: false,
      timeZone: 8,
      titleText: _stringValue(data['title']) ?? '${sourceType.displayName}地震信息',
      reportNumText: whewsCatalogReportText(data),
      useShindo: false,
      maxIntensity: maxIntensity,
      className: _setClassName(maxIntensity, false, false),
      hypocenter: catalogDisplayLocation(location, lat, lng),
      originTime:
          _parseTime(data['shockTime'], 8) ?? _parseTime(data['originTime'], 8),
      reportTime:
          _parseTime(data['updateTime'], 8) ??
          _parseTime(data['createTime'], 8) ??
          _parseTime(data['reportTime'], 8),
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, 8),
      lat: hasLocation ? lat : null,
      lng: hasLocation ? lng : null,
      isCanceled: data['cancel'] == true || data['isCancel'] == true,
      apiTypeLabel: 'WHEWS',
    );
  }

  static double? _catalogNumber(dynamic value) {
    final number = _parseDouble(value);
    return number != null && number.isFinite ? number : null;
  }

  /// Converts a feed that has no dedicated adapter.
  ///
  /// Card title uses [data['title']], matching adapted WHEWS generic sources.
  /// The corner API label uses the confirmed transport API for aggregator
  /// feeds, or [data['title']] for direct HTTP feeds.
  static UnifiedQuakeData convertUnadapted({
    required String apiName,
    required int origin,
    required Map<String, dynamic> data,
    String? sourceKey,
  }) {
    final titleFromPayload = _unadaptedTitleFromPayload(data);
    final title = titleFromPayload;
    final apiTypeLabel = _unadaptedApiTypeLabel(
      origin,
      titleFromPayload: titleFromPayload,
    );
    final normalizedApi = _normalizeSourceKey(apiName);
    final key =
        sourceKey ??
        (origin == _originWhews
            ? 'whews_$normalizedApi'
            : 'unadapted_$normalizedApi');
    final payload = Map<String, dynamic>.from(data);
    // Keep hypocenter on the location/placeName fields. Do not fall back to
    // title, which may hold the institution name.
    payload['location'] = _stringValue(
      data['location'] ?? data['placeName'] ?? data['HypoCenter'],
    );
    payload.remove('title');
    final event = _genericInfo(
      source: key,
      origin: origin,
      data: payload,
      title: title,
      timeZone: 8,
    )!;
    final reportText = origin == _originWhews
        ? whewsCatalogReportText(data)
        : _unadaptedReportText(data);
    return event.copyWith(
      apiTypeLabel: apiTypeLabel,
      reportNumText: reportText,
    );
  }

  static String _normalizeSourceKey(String value) {
    return value.trim().toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_');
  }

  static String? _unadaptedTransportApiLabel(int origin) {
    return switch (origin) {
      _originWolfx => 'Wolfx',
      _originFan => 'FAN',
      _originP2p => 'P2PQ',
      _originWhews => 'WHEWS',
      _ => null,
    };
  }

  static String _unadaptedApiTypeLabel(
    int origin, {
    required String titleFromPayload,
  }) {
    final transportApi = _unadaptedTransportApiLabel(origin);
    if (transportApi != null) return transportApi;
    return titleFromPayload;
  }

  /// Card title uses [data['title']], matching adapted WHEWS generic sources.
  static String _unadaptedTitleFromPayload(Map<String, dynamic> data) {
    return _stringValue(data['title']) ?? '';
  }

  static String _unadaptedReportText(Map<String, dynamic> data) {
    return whewsCatalogReportText(data);
  }

  static bool isUnadaptedSourceKey(String source) {
    return source.startsWith('unadapted_') ||
        (source.startsWith('whews_') &&
            !whewsCatalogSources.containsKey(source) &&
            source != 'whews_va');
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // EEW 预警源
  // ═══════════════════════════════════════════════════════════════════════════

  static UnifiedQuakeData? _jmaEew(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    if (data['isTraining'] == true) return null;
    if (data['isCancel'] == true) {
      return UnifiedQuakeData(
        source: source,
        origin: origin,
        eventId: '${data['EventID'] ?? data['eventId'] ?? ''}',
        isEew: true,
        timeZone: 9,
        titleText: '${_trainPrefix(data)}緊急地震速報（キャンセル）',
        reportNumText: origin == _originWolfx
            ? '第${data['Serial']}報'
            : '第${data['updates'] ?? 1}報',
        useShindo: true,
        maxIntensity: 'なし',
        className: 'dark-gray',
        hypocenter: '取り消されました',
        originTime: _parseTime(
          data['OriginTime'] ?? data['originTime'] ?? data['shockTime'],
          9,
        ),
        reportTime: _parseTime(
          data['ReportTime'] ??
              data['reportTime'] ??
              data['AnnouncedTime'] ??
              data['updateTime'] ??
              data['createTime'],
          9,
        ),
        magnitude: _parseDouble(data['Magunitude'] ?? data['magnitude']) ?? -1,
        isCanceled: true,
        isAssumption: NativeJmaEew.isPlum(
          source: source,
          isEew: true,
          isAssumption: data['isAssumption'] == true,
          wireIsPlum: data['isPLUM'] == true,
        ),
      );
    }

    final isWarn = data['isWarn'] == true;
    final warnStr = isWarn ? '（警報）' : '';
    String title;
    if (origin == _originWolfx) {
      title = '${_trainPrefix(data)}${data['Title'] ?? '緊急地震速報$warnStr'}';
    } else {
      final infoTypeName = data['infoTypeName'] as String? ?? '';
      title =
          '${_trainPrefix(data)}緊急地震速報（${infoTypeName.isNotEmpty ? infoTypeName : (isWarn ? '警報' : '予報')}）';
    }

    final shindo = (data['MaxIntensity'] ?? data['jmaShindo']) as String?;
    final useShindo = true;
    final className = _setClassName(shindo, useShindo, false);
    final eventId = origin == _originWolfx
        ? '${data['EventID'] ?? ''}'
        : '${data['eventId'] ?? ''}';
    final reportNumText = origin == _originWolfx
        ? '第${data['Serial']}報${data['isFinal'] == true ? '（最終）' : ''}'
        : '第${data['updates'] ?? 1}報${data['isFinal'] == true ? '（最終）' : ''}';

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: eventId,
      isEew: true,
      timeZone: 9,
      titleText: title,
      reportNumText: reportNumText,
      useShindo: useShindo,
      maxIntensity: _normalizeJmaShindo(shindo),
      className: className,
      hypocenter: '${data['Hypocenter'] ?? data['location'] ?? ''}',
      originTime: _parseTime(
        (data['OriginTime'] ?? data['originTime']) as String?,
        9,
      ),
      reportTime: _parseTime(
        data['ReportTime'] ??
            data['reportTime'] ??
            data['AnnouncedTime'] ??
            data['updateTime'] ??
            data['createTime'],
        9,
      ),
      magnitude: _parseDouble(data['Magunitude'] ?? data['magnitude']) ?? -1,
      depth: _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
      depthText: _formatDepthText(
        _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
        9,
      ),
      lat: _parseDouble(data['Latitude'] ?? data['latitude']) ?? 0,
      lng: _parseDouble(data['Longitude'] ?? data['longitude']) ?? 0,
      isWarn: isWarn,
      isFinal: data['isFinal'] == true,
      isCanceled: false,
      isAssumption: NativeJmaEew.isPlum(
        source: source,
        isEew: true,
        isAssumption: data['isAssumption'] == true,
        wireIsPlum: data['isPLUM'] == true,
      ),
      warnArea: _parseJmaWarnArea(data, origin),
    );
  }

  static String _parseJmaWarnArea(Map<String, dynamic> data, int origin) {
    if (origin == _originWolfx) {
      final warnArea = data['WarnArea'];
      if (warnArea is! Map) return '';
      final chiiki = warnArea['Chiiki'];
      final shindo1 = warnArea['Shindo1'];
      if (chiiki is! List || shindo1 is! List) return '';
      final items = <Map<String, String>>[];
      for (int i = 0; i < chiiki.length && i < shindo1.length; i++) {
        final name = chiiki[i]?.toString() ?? '';
        final intensity = shindo1[i]?.toString() ?? '';
        if (name.isEmpty) continue;
        items.add({
          'name': name,
          'intensity': intensity,
          'className': _setClassName(intensity, true, false),
        });
      }
      return items.isNotEmpty ? json.encode(items) : '';
    }
    return '';
  }

  static UnifiedQuakeData? _cwaEew(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final shindoText = _stringValue(
      data['MaxIntensity'] ?? data['jmaShindo'] ?? data['maxIntensity'],
    );
    final useShindo = true;
    final className = _setClassName(shindoText, useShindo, false);
    final isCanceled = data['isCancel'] == true || data['cancel'] == true;
    final isWarn = _isCwaWarn(shindoText);
    final cancelTitle = shindoText == 'Cancel' || isCanceled;
    final eventId =
        _stringValue(
          data['EventID'] ?? data['ID'] ?? data['eventId'] ?? data['id'],
        ) ??
        '';
    final hypocenter =
        _stringValue(
          data['HypoCenter'] ??
              data['Hypocenter'] ??
              data['placeName'] ??
              data['location'],
        ) ??
        '';

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: eventId,
      isEew: true,
      timeZone: 8,
      titleText: cancelTitle ? '中央氣象署 地震預警（キャンセル）' : '中央氣象署 地震預警',
      reportNumText: origin == _originWolfx
          ? '第${data['ReportNum']}報'
          : '第${data['updates'] ?? 1}報',
      useShindo: useShindo,
      maxIntensity: cancelTitle ? 'なし' : _normalizeJmaShindo(shindoText),
      className: cancelTitle ? 'dark-gray' : className,
      hypocenter: cancelTitle ? '取り消されました' : hypocenter,
      originTime: _parseTime(
        (data['OriginTime'] ?? data['originTime'] ?? data['shockTime'])
            as String?,
        8,
      ),
      reportTime: _parseTime(
        (data['ReportTime'] ??
                data['reportTime'] ??
                data['createTime'] ??
                data['shockTime'])
            as String?,
        8,
      ),
      magnitude: _parseDouble(data['Magunitude'] ?? data['magnitude']) ?? -1,
      depth: _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
      depthText: _formatDepthText(
        _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
        8,
      ),
      lat: _parseDouble(data['Latitude'] ?? data['latitude']),
      lng: _parseDouble(data['Longitude'] ?? data['longitude']),
      isWarn: isWarn,
      isFinal: data['isFinal'] == true || data['final'] == true,
      isCanceled: cancelTitle,
      isAssumption: false,
      warnArea: cancelTitle ? '' : _cwaWarnAreaJson(data['warnArea']),
    );
  }

  static String _cwaWarnAreaJson(Object? value) {
    if (value is String) return value;
    if (value is List) return jsonEncode(value);
    return '';
  }

  static UnifiedQuakeData? _ceaEew(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final intensityRaw = origin == _originWolfx
        ? _parseDouble(data['MaxIntensity'])
        : origin == _originWhews
        ? _whewsReportedEewIntensity(data)
        : _parseDouble(data['maxIntensity']);
    // The existing badge rounds once; do not first round to one decimal.
    final intensityText = intensityRaw == null
        ? '-'
        : origin == _originWhews
        ? intensityRaw.toString()
        : intensityRaw.toStringAsFixed(1);
    final isWarn = intensityRaw != null && intensityRaw >= 6.5;
    final reportNumText = origin == _originWolfx
        ? '第${(data['ReportNum'] ?? data['ReportCount']) ?? '1'}報'
        : '第${data['updates'] ?? 1}報';

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['EventID'] ?? data['eventId'] ?? ''}',
      isEew: true,
      timeZone: 8,
      titleText: '中国地震预警网地震预警',
      reportNumText: reportNumText,
      useShindo: false,
      maxIntensity: intensityText,
      className: _setClassName(intensityText, false, false),
      hypocenter:
          '${data['HypoCenter'] ?? data['Hypocenter'] ?? data['location'] ?? ''}',
      originTime: _parseTime(
        (data['OriginTime'] ?? data['originTime']) as String?,
        8,
      ),
      magnitude:
          _parseDouble(
            data['Magnitude'] ?? data['Magunitude'] ?? data['magnitude'],
          ) ??
          -1,
      depth: _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
      depthText: _formatDepthText(
        _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
        8,
      ),
      lat: _parseDouble(data['Latitude'] ?? data['latitude']) ?? 0,
      lng: _parseDouble(data['Longitude'] ?? data['longitude']) ?? 0,
      isWarn: isWarn,
      isFinal: data['isFinal'] == true,
      isCanceled: false,
      isAssumption: false,
    );
  }

  static UnifiedQuakeData? _scEew(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final intensityRaw = origin == _originWolfx
        ? _parseDouble(data['MaxIntensity'] ?? data['maxIntensity'])
        : _parseDouble(data['maxIntensity']);
    final isWarn = intensityRaw != null && intensityRaw >= 6.5;

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: _regionalEewBaseEventId(data),
      isEew: true,
      timeZone: 8,
      titleText: '四川省地震局地震预警',
      reportNumText: origin == _originWolfx
          ? '第${data['ReportNum'] ?? '1'}報'
          : '第${data['updates'] ?? 1}報',
      useShindo: false,
      maxIntensity: intensityRaw != null
          ? intensityRaw.toStringAsFixed(1)
          : '-',
      className: _setClassName(intensityRaw?.toStringAsFixed(1), false, false),
      hypocenter:
          '${data['HypoCenter'] ?? data['Hypocenter'] ?? data['location'] ?? ''}',
      originTime: _parseTime(
        (data['OriginTime'] ?? data['originTime']) as String?,
        8,
      ),
      magnitude:
          _parseDouble(
            data['Magnitude'] ?? data['Magunitude'] ?? data['magnitude'],
          ) ??
          -1,
      depth: _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
      depthText: _formatDepthText(
        _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
        8,
      ),
      lat: _parseDouble(data['Latitude'] ?? data['latitude']) ?? 0,
      lng: _parseDouble(data['Longitude'] ?? data['longitude']) ?? 0,
      isWarn: isWarn,
      isFinal: data['isFinal'] == true,
      isCanceled: false,
      isAssumption: false,
    );
  }

  static UnifiedQuakeData? _cqEew(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final intensityRaw = origin == _originWolfx
        ? _parseDouble(data['MaxIntensity'] ?? data['maxIntensity'])
        : _parseDouble(data['maxIntensity']);
    final isWarn = intensityRaw != null && intensityRaw >= 6.5;

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['EventID'] ?? data['eventId'] ?? ''}',
      isEew: true,
      timeZone: 8,
      titleText: '重庆市地震局地震预警',
      reportNumText: origin == _originWolfx
          ? '第${data['ReportNum'] ?? '1'}報'
          : '第${data['updates'] ?? 1}報',
      useShindo: false,
      maxIntensity: intensityRaw != null
          ? intensityRaw.toStringAsFixed(1)
          : '-',
      className: _setClassName(intensityRaw?.toStringAsFixed(1), false, false),
      hypocenter:
          '${data['HypoCenter'] ?? data['Hypocenter'] ?? data['location'] ?? ''}',
      originTime: _parseTime(
        (data['OriginTime'] ?? data['originTime']) as String?,
        8,
      ),
      magnitude:
          _parseDouble(
            data['Magnitude'] ?? data['Magunitude'] ?? data['magnitude'],
          ) ??
          -1,
      depth: _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
      depthText: _formatDepthText(
        _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
        8,
      ),
      lat: _parseDouble(data['Latitude'] ?? data['latitude']) ?? 0,
      lng: _parseDouble(data['Longitude'] ?? data['longitude']) ?? 0,
      isWarn: isWarn,
      isFinal: data['isFinal'] == true,
      isCanceled: false,
      isAssumption: false,
    );
  }

  static UnifiedQuakeData? _fjEew(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    // Some Fujian reports omit this field. Consume only a source-reported
    // maximum; missing or invalid data is not an epicentral estimate.
    final reportedMaximum = origin == _originWolfx
        ? _parseDouble(data['MaxIntensity'] ?? data['maxIntensity'])
        : _parseDouble(data['maxIntensity']);
    final intensityRaw = reportedMaximum != null &&
            reportedMaximum.isFinite &&
            reportedMaximum >= 0
        ? reportedMaximum
        : null;
    final isWarn = intensityRaw != null && intensityRaw >= 6.5;

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: _regionalEewBaseEventId(data),
      isEew: true,
      timeZone: 8,
      titleText: '福建省地震局地震预警',
      reportNumText: origin == _originWolfx
          ? '第${data['ReportNum'] ?? '1'}報'
          : '第${data['updates'] ?? 1}報',
      useShindo: false,
      maxIntensity: intensityRaw != null
          ? intensityRaw.toStringAsFixed(1)
          : '-',
      className: _setClassName(intensityRaw?.toStringAsFixed(1), false, false),
      hypocenter:
          '${data['HypoCenter'] ?? data['Hypocenter'] ?? data['location'] ?? ''}',
      originTime: _parseTime(
        (data['OriginTime'] ?? data['originTime']) as String?,
        8,
      ),
      magnitude:
          _parseDouble(
            data['Magnitude'] ?? data['Magunitude'] ?? data['magnitude'],
          ) ??
          -1,
      depth: _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
      depthText: _formatDepthText(
        _parseDouble(data['Depth'] ?? data['depth']) ?? -1,
        8,
      ),
      lat: _parseDouble(data['Latitude'] ?? data['latitude']) ?? 0,
      lng: _parseDouble(data['Longitude'] ?? data['longitude']) ?? 0,
      isWarn: isWarn,
      isFinal: data['isFinal'] == true,
      isCanceled: false,
      isAssumption: false,
    );
  }

  static UnifiedQuakeData? _kmaEew(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final whewsIntensity = origin == _originWhews
        ? _stringValue(
            data['maxMmiLabel'] ?? data['maxIntensity'] ?? data['maxMmi'],
          )
        : null;
    final intensityRaw = _parseIntensityValue(
      origin == _originWhews
          ? _whewsReportedEewIntensity(data)
          : data['maxIntensity'],
    );
    // WHEWS explicitly identifies KMA EEW by its isWarn field (magnitude,
    // not MMI). Only a missing flag uses the old intensity-based behavior.
    final reportedWarn = origin == _originWhews ? data['isWarn'] : null;
    final isWarn = reportedWarn is bool
        ? reportedWarn
        : intensityRaw != null && intensityRaw >= 6.5;
    final maxIntensity =
        intensityRaw != null &&
            whewsIntensity?.isNotEmpty == true &&
            parseReportedIntensity(whewsIntensity) == intensityRaw
        ? whewsIntensity!
        : intensityRaw != null
        ? (origin == _originWhews
              ? intensityRaw.toString()
              : intensityRaw.toStringAsFixed(1))
        : '-';
    // WHEWS documents shockTime and createTime as UTC+8 wall-clock
    // strings; the numeric originTime is an absolute Unix timestamp.
    final isWhews = origin == _originWhews;
    final timeZone = isWhews ? 8 : 9;
    final originTime = (isWhews ? _parseTime(data['shockTime'], timeZone) : null) ??
        _parseTime(data['originTime'], timeZone);
    final reportTime = isWhews
        ? _parseTime(data['createTime'], timeZone) ??
              _parseTime(data['reportTime'], timeZone) ??
              _parseTime(data['updateTime'], timeZone)
        : null;
    final latitude = _parseDouble(data['latitude']);
    final longitude = _parseDouble(data['longitude']);
    final originalLocation = '${data['location'] ?? ''}';
    final location = _stringValue(data['placename_zh']) ??
        kmaDisplayLocation(originalLocation, latitude, longitude);

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: true,
      timeZone: timeZone,
      titleText: '韩国气象厅地震预警',
      reportNumText:
          '第${isWhews ? (_positiveReportNumber(data['updates']) ?? 1) : (data['updates'] ?? 1)}報',
      useShindo: false,
      maxIntensity: maxIntensity,
      className: _setClassName(maxIntensity, false, false),
      hypocenter: location,
      originTime: originTime,
      reportTime: reportTime,
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(
        _parseDouble(data['depth']) ?? -1,
        9,
        japanese: false,
      ),
      lat: latitude ?? 0,
      lng: longitude ?? 0,
      isWarn: isWarn,
      isFinal: false,
      isCanceled: false,
      isAssumption: false,
      reportedMaxIntensityAreas: origin == _originWhews
          ? UnifiedQuakeData.parseReportedMaxIntensityAreas(
              data['maxIntensityArea'],
            )
          : const [],
    );
  }

  static UnifiedQuakeData? _sa(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final intensityRaw = origin == _originWhews
        ? _whewsReportedEewIntensity(data)
        : _parseDouble(data['maxIntensity']);
    final intensityText = intensityRaw == null
        ? '-'
        : origin == _originWhews
        ? intensityRaw.toString()
        : intensityRaw.toStringAsFixed(1);
    final isWarn = intensityRaw != null && intensityRaw >= 6.5;
    final parsedReportNumber = _parseInt(data['updates']);
    final reportNumber = parsedReportNumber != null && parsedReportNumber > 0
        ? parsedReportNumber
        : 1;
    // FAN documents /sa shockTime as UTC+8. WHEWS carries the same FAN
    // contract; this path does not contain a native UTC-8 wall-clock field.
    const timeZone = 8;

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: true,
      timeZone: timeZone,
      titleText: 'ShakeAlert Earthquake Early Warning',
      reportNumText: '第$reportNumber報',
      useShindo: false,
      maxIntensity: intensityText,
      className: _setClassName(intensityText, false, false),
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, timeZone),
      reportTime: _parseTime(
        data['reportTime'] ?? data['updateTime'] ?? data['createTime'],
        timeZone,
      ),
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(_parseDouble(data['depth']) ?? -1, timeZone),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
      isWarn: isWarn,
      isFinal: false,
      isCanceled: false,
      isAssumption: false,
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // Eqlist 信息源
  // ═══════════════════════════════════════════════════════════════════════════

  static UnifiedQuakeData? _jmaEqlist(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    if (origin == _originP2p) {
      return _p2pJmaEqlist(source, data);
    }
    return _wolfxJmaEqlist(source, data);
  }

  static UnifiedQuakeData? convertWolfxJmaDetail(
    Map<String, dynamic> row, {
    required bool isSnapshot,
  }) {
    final report = row['report'] as Map<String, dynamic>;
    final product = report['product'];
    final eventId = row['eventId'] as String;
    final canceled = report['status'] == 'cancelled';
    final infoType = switch (report['status']) {
      'corrected' => '訂正',
      'cancelled' => '取消',
      _ => '',
    };
    final observation = report['observation'] as Map? ?? const {};
    final hypocenter = row['hypocenter'] as Map? ?? const {};
    final place = _stringValue(hypocenter['name']) ?? '';
    final lat = _parseDouble(hypocenter['latitude']);
    final lng = _parseDouble(hypocenter['longitude']);
    final hasLocation = _hasValidJmaCoordinates(lat, lng);
    final depth = _parseJmaDepth(hypocenter['depth']);
    final magnitude = _validMagnitude(report['magnitude']);
    final reportTime = report['time'] ?? report['issuedAt'];
    final areas = observation['areas'] as List? ?? const [];
    final intensity = _knownJmaShindo(observation['maxIntensity']);
    final payload = snapshotSourcePayload({
      'eventId': eventId,
      'report': report,
      if (row['hypocenter'] != null) 'hypocenter': hypocenter,
    });

    if (product == 'VXSE62') {
      final level = _parseInt(observation['maxLongPeriod']) ?? 0;
      if (!canceled && (level < 1 || level > 4)) return null;
      final prefectures = row['prefectures'] as List;
      final regions = <JmaLpgmRegion>[];
      final stations = <JmaLpgmStation>[];
      for (final (index, item) in areas.indexed) {
        if (item is! Map) continue;
        final name = _stringValue(item['name']) ?? '';
        final areaLevel = _parseInt(item['lg']) ?? 0;
        if (name.isNotEmpty && areaLevel >= 1 && areaLevel <= 4) {
          regions.add(
            JmaLpgmRegion(
              name: name,
              code: _stringValue(item['code']) ?? '',
              maxLgInt: areaLevel,
              maxInt: _knownJmaShindo(item['int']) ?? '',
            ),
          );
        }
        final areaStations = item['stations'];
        if (areaStations is! List) continue;
        for (final station in areaStations.whereType<Map>()) {
          final stationName = _stringValue(station['name']) ?? '';
          final stationLevel = _parseInt(station['lg']) ?? 0;
          if (stationName.isEmpty || stationLevel < 1 || stationLevel > 4) {
            continue;
          }
          final periods = station['periods'];
          final classes = <JmaLpgmPeriodValue>[];
          final amplitudes = <JmaLpgmPeriodValue>[];
          if (periods is List) {
            for (final period in periods.whereType<Map>()) {
              final band = _parseDouble(period['period']);
              if (band == null || band < 1 || band > 7 || band % 1 != 0) {
                continue;
              }
              final rank = _parseDouble(period['class']);
              final sva = _parseDouble(period['sva']);
              if (rank != null) {
                classes.add(
                  JmaLpgmPeriodValue(band: band.toInt(), value: rank),
                );
              }
              if (sva != null) {
                amplitudes.add(
                  JmaLpgmPeriodValue(band: band.toInt(), value: sva),
                );
              }
            }
          }
          stations.add(
            JmaLpgmStation(
              name: stationName,
              code: _stringValue(station['code']) ?? '',
              intensity: _knownJmaShindo(station['int']) ?? '',
              lgInt: stationLevel,
              sva: _parseDouble(station['sva']),
              lgIntPerPeriod: List.unmodifiable(classes),
              svaPerPeriod: List.unmodifiable(amplitudes),
              prefecture: prefectures[index] as String,
              area: name,
            ),
          );
        }
      }
      final comments = report['comments'] as Map? ?? const {};
      final urls = comments['urls'];
      final bulletin = JmaLpgmBulletin(
        eventId: eventId,
        serial: _parseInt(report['serial']) ?? 1,
        infoType: infoType,
        headline: _stringValue(report['text']) ?? '',
        maxInt: intensity ?? '',
        maxLgInt: canceled ? 0 : level,
        lgCategory: _stringValue(observation['longPeriodCategory']) ?? '',
        originTime: DateTime.tryParse('${report['originTime'] ?? ''}'),
        reportTime: DateTime.tryParse('${reportTime ?? ''}'),
        publishedAt: DateTime.tryParse('${report['issuedAt'] ?? ''}'),
        hypocenter: place,
        latitude: hasLocation ? lat : null,
        longitude: hasLocation ? lng : null,
        depthKm: depth >= 0 ? depth : null,
        magnitude: magnitude > 0 ? magnitude : null,
        detailUrl: urls is List && urls.isNotEmpty ? '${urls.first}' : '',
        regions: List.unmodifiable(regions),
        stations: List.unmodifiable(stations),
      );
      return jmaLpgmToUnified(bulletin).copyWith(
        origin: _originWolfx,
        apiTypeLabel: 'Wolfx',
        isCanceled: canceled,
        isSnapshot: isSnapshot,
        useSourceTimeForExpiry: true,
        sourcePayload: payload,
      );
    }

    final reportedAreas = _parseWhewsJmaIntensities([
      {
        'areas': [
          for (final area in areas.whereType<Map>())
            {'name': area['name'], 'maxIntensity': area['int']},
        ],
      },
    ]);
    final shindo = intensity ?? reportedAreas.maxIntensity;
    return UnifiedQuakeData(
      source: 'jmaEqlist',
      origin: _originWolfx,
      eventId: eventId,
      isEew: false,
      timeZone: 9,
      titleText: _p2pTitleText(switch (product) {
        'VXSE51' => 'ScalePrompt',
        'VXSE52' => 'Destination',
        _ => 'ScaleAndDestination',
      }),
      reportNumText: infoType,
      useShindo: true,
      maxIntensity: _normalizeJmaShindo(shindo),
      className: canceled ? 'dark-gray' : _setClassName(shindo, true, false),
      hypocenter: place,
      originTime: _parseTime(
        report['originTime'] ??
            (product == 'VXSE51' ? report['targetTime'] : null),
        9,
      ),
      reportTime: _parseTime(report['issuedAt'] ?? reportTime, 9),
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, 9),
      lat: hasLocation ? lat : null,
      lng: hasLocation ? lng : null,
      isCanceled: canceled,
      warnArea: canceled ? '' : reportedAreas.warnArea,
      apiTypeLabel: 'Wolfx',
      isSnapshot: isSnapshot,
      useSourceTimeForExpiry: true,
      sourcePayload: payload,
    );
  }

  static UnifiedQuakeData jmaLpgmToUnified(JmaLpgmBulletin bulletin) =>
      UnifiedQuakeData(
        source: 'jmaLpgm',
        origin: 7,
        eventId: bulletin.eventId,
        isEew: false,
        timeZone: 9,
        titleText: jmaLpgmObservationTitle,
        reportNumText: bulletin.serial > 0 ? '第${bulletin.serial}报' : '',
        useShindo: false,
        maxIntensity: bulletin.maxLgInt.toString(),
        className: switch (bulletin.maxLgInt) {
          1 => 'yellow',
          2 => 'orange',
          3 => 'red',
          4 => 'purple',
          _ => 'gray',
        },
        hypocenter: bulletin.hypocenter,
        originTime: bulletin.originTime,
        reportTime: bulletin.reportTime,
        magnitude: bulletin.magnitude ?? -1,
        depth: bulletin.depthKm ?? -1,
        depthText: bulletin.depthKm == null
            ? ''
            : '深度 ${bulletin.depthKm!.toStringAsFixed(0)}km',
        lat: bulletin.latitude,
        lng: bulletin.longitude,
        apiTypeLabel: 'JMA · VXSE62',
        isJmaLpgm: true,
        jmaLpgmBulletin: bulletin,
      );

  static UnifiedQuakeData? _wolfxJmaEqlist(
    String source,
    Map<String, dynamic> data,
  ) {
    final shindo = data['shindo'] as String?;
    final useShindo = true;
    var title = '${data['Title'] ?? '地震情報'}';
    final isVolcanoWolfx =
        _isForeignVolcanoEruption(data['Title']) ||
        _isForeignVolcanoEruption(data['Comments']) ||
        _isForeignVolcanoEruption(data['location']);
    if (isVolcanoWolfx) {
      title = '遠地噴火に関する情報';
    } else if (title == '遠地地震情報' || title == '遠地地震') {
      title = '遠地地震に関する情報';
    }
    final depthRaw =
        data['depth']?.toString().replaceAll('km', '').trim() ?? '';
    final depthVal = _parseDouble(depthRaw) ?? -1;

    return UnifiedQuakeData(
      source: source,
      origin: _originWolfx,
      eventId: '${data['EventID'] ?? data['md5'] ?? ''}',
      isEew: false,
      timeZone: 9,
      titleText: title,
      reportNumText: '',
      useShindo: useShindo,
      maxIntensity: _normalizeJmaShindo(shindo),
      className: _setClassName(shindo, useShindo, false),
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime((data['time_full'] ?? data['time']) as String?, 9),
      reportTime: _parseTime(data['ReportTime'] as String?, 9),
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: depthVal,
      depthText: _formatDepthText(depthVal, 9),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
    );
  }

  static UnifiedQuakeData? _p2pJmaEqlist(
    String source,
    Map<String, dynamic> data, {
    String? p2pWarnArea,
    (String, String)? p2pMaximum,
    (String, double, double, double?, double?)? p2pQuakeFields,
    (String, DateTime?, DateTime?)? p2pClock,
    String? p2pTitle,
  }) {
    final issue = data['issue'] as Map<String, dynamic>?;
    final earthquake = data['earthquake'] as Map<String, dynamic>?;
    if (issue == null) return null;

    final issueType = issue['type'] as String? ?? '';
    final isScalePrompt = issueType == 'ScalePrompt';
    final (hypocent, mag, depth, lat, lng) = p2pQuakeFields ??
        _legacyP2pQuakeFields(earthquake?['hypocenter'], isScalePrompt);
    String? maxIntensityStr;
    if (p2pMaximum == null) {
      maxIntensityStr = _p2pMaxScaleToShindo(_parseInt(earthquake?['maxScale']));
      if (isScalePrompt && maxIntensityStr == '不明') {
        maxIntensityStr = _extractScalePromptShindo(data);
      }
    }

    final (eventId, originTime, reportTime) = p2pClock ??
        _legacyP2pClock(earthquake?['time'] as String?, issue, data['_id']);

    final warnArea = p2pWarnArea ?? _parseP2pPoints(data);

    return UnifiedQuakeData(
      source: source,
      origin: _originP2p,
      eventId: eventId,
      isEew: false,
      timeZone: 9,
      titleText: p2pTitle ?? _p2pTitleText(issueType, data),
      reportNumText: '',
      useShindo: true,
      maxIntensity: p2pMaximum?.$1 ?? _normalizeJmaShindo(maxIntensityStr),
      className: p2pMaximum?.$2 ?? _setClassName(maxIntensityStr, true, false),
      hypocenter: hypocent,
      originTime: originTime,
      reportTime: reportTime,
      magnitude: mag,
      depth: depth,
      depthText: _formatDepthText(depth, 9),
      lat: lat,
      lng: lng,
      warnArea: warnArea,
    );
  }


  static (String, double, double, double?, double?) _legacyP2pQuakeFields(
    Object? rawHypocenter,
    bool isScalePrompt,
  ) {
    final hypocenter = rawHypocenter is Map
        ? Map<String, dynamic>.from(rawHypocenter)
        : null;
    final name = hypocenter?['name']?.toString().trim() ?? '';
    final hasName = name.isNotEmpty && !_isInvestigatingText(name);
    final rawLat = _parseDouble(hypocenter?['latitude']);
    final rawLng = _parseDouble(hypocenter?['longitude']);
    final hasLocation = hasName && _hasValidJmaCoordinates(rawLat, rawLng);
    return (
      hasName ? name : '',
      isScalePrompt && !hasName ? -1.0 : _validMagnitude(hypocenter?['magnitude']),
      hasName ? _parseJmaDepth(hypocenter?['depth']) : -1,
      hasLocation ? rawLat : null,
      hasLocation ? rawLng : null,
    );
  }


  static (String, DateTime?, DateTime?) _legacyP2pClock(
    String? earthquakeClock,
    Map<String, dynamic> issue,
    Object? outerId,
  ) {
    final issueClock = issue['time'] as String?;
    final id = earthquakeClock?.replaceAll('/', '-').trim() ??
        '${issue['eventId'] ?? outerId ?? ''}';
    return (id, _parseTime(earthquakeClock ?? issueClock, 9), _parseTime(issueClock, 9));
  }

  static String _parseP2pPoints(Map<String, dynamic> data) {
    final points = data['points'] as List?;
    if (points == null || points.isEmpty) return '';

    final maxScaleByName = <String, int?>{};
    for (final p in points) {
      if (p is! Map<String, dynamic>) continue;
      final addr = p['addr']?.toString() ?? '';
      final isArea = p['isArea'] == true;
      final scale = _parseInt(p['scale']);

      String name;
      if (isArea) {
        name = addr;
      } else {
        name = JmaSeisIntLoc.getSectForStation(addr) ?? addr;
      }

      if (name.isNotEmpty) {
        final existing = maxScaleByName[name];
        if (existing == null || (scale ?? -1) > existing) {
          maxScaleByName[name] = scale;
        }
      }
    }
    final items = maxScaleByName.entries
        .map((entry) {
          final intensity = _p2pScaleToShindo(entry.value);
          final className = _setClassName(intensity, true, false);
          return {
            'name': entry.key,
            'intensity': intensity,
            'className': className,
          };
        })
        .toList(growable: false);
    return items.isNotEmpty ? json.encode(items) : '';
  }

  static String _p2pScaleToShindo(int? scale) {
    if (scale == null || scale <= 0) return '0';
    final s = scale / 10.0;
    if (s < 0.5) return "0";
    if (s < 1.5) return "1";
    if (s < 2.5) return "2";
    if (s < 3.5) return "3";
    if (s < 4.5) return "4";
    if (s < 5.0) return "5-";
    if (s < 5.5) return "5+";
    if (s < 6.0) return "6-";
    if (s < 6.5) return "6+";
    return "7";
  }

  static String _p2pMaxScaleToShindo(int? maxScale) {
    if (maxScale == null || maxScale <= 0) return '不明';
    return _p2pScaleToShindo(maxScale);
  }

  static bool _isForeignVolcanoEruption(dynamic text) {
    if (text == null) return false;
    final s = text.toString();
    if (s.isEmpty) return false;
    return s.contains('大規模な噴火') ||
        (s.contains('噴火') && (s.contains('火山') || s.contains('VAAC')));
  }

  static String _p2pTitleText(String issueType, [Map<String, dynamic>? data]) {
    if (issueType == 'Foreign') {
      final comments = data?['comments'];
      final commentText = comments is Map
          ? '${comments['freeFormComment'] ?? ''} ${comments['forecast'] ?? ''}'
          : '';
      final eq = data?['earthquake'];
      final eqComment = eq is Map ? '${eq['freeFormComment'] ?? ''}' : '';
      if (_isForeignVolcanoEruption(commentText) ||
          _isForeignVolcanoEruption(eqComment)) {
        return '遠地噴火に関する情報';
      }
      return '遠地地震に関する情報';
    }
    switch (issueType) {
      case 'ScalePrompt':
        return '震度速報';
      case 'Destination':
        return '震源に関する情報';
      case 'ScaleAndDestination':
        return '震度・震源に関する情報';
      case 'DetailScale':
        return '各地の震度に関する情報';
      case 'Foreign':
        return '遠地地震に関する情報';
      case 'Other':
        return 'その他の情報';
      default:
        return '地震情報';
    }
  }

  static String _extractScalePromptShindo(Map<String, dynamic> data) {
    final points = data['points'] as List<dynamic>?;
    if (points == null || points.isEmpty) return '-';
    int maxScale = -1;
    for (final p in points) {
      final scale = _parseInt(p['scale']);
      if (scale != null && scale > maxScale) maxScale = scale;
    }
    if (maxScale < 0) return '-';
    return _p2pMaxScaleToShindo(maxScale);
  }

  static UnifiedQuakeData? _cwaEqlist(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final expTech = origin == 0 && data.containsKey('time');
    final observedRanks = CwaReportIntensities.countyRanks(data);
    final reportRank = expTech
        ? CwaReportIntensities.encodedRank(data['int'])
        : null;
    final maximumObserved = observedRanks.isEmpty
        ? null
        : observedRanks.values.reduce((a, b) => a > b ? a : b);
    final maximumLabel = maximumObserved == null
        ? null
        : CwaIntensityPrediction.labels[maximumObserved];
    final shindoText = expTech
        ? (reportRank ?? maximumObserved) == null
              ? null
              : CwaIntensityPrediction.labels[(reportRank ?? maximumObserved)!]
        : (data['jmaShindo'] ?? data['maxIntensity'])?.toString() ??
              maximumLabel;
    final originTime = _parseTime(
      expTech ? data['time'] : data['originTime'],
      8,
    );
    if (expTech &&
        (data['id'] is! String ||
            (data['id'] as String).isEmpty ||
            originTime == null ||
            [
              'mag',
              'lat',
              'lon',
              'depth',
            ].any((key) => _catalogNumber(data[key]) == null))) {
      return null;
    }
    final rawLocation =
        '${data['location'] ?? data['loc'] ?? data['placeName'] ?? ''}';
    final location = cwaDisplayLocation(rawLocation);
    final useShindo = true;

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? data['id'] ?? ''}',
      isEew: false,
      timeZone: 8,
      titleText: '中央氣象署 地震報告',
      reportNumText: '',
      useShindo: useShindo,
      maxIntensity: _normalizeJmaShindo(shindoText),
      className: _setClassName(shindoText, useShindo, false),
      hypocenter: location,
      originTime: originTime,
      // WHEWS 提供真实 updateTime；旧来源继续保留原有 +5 分钟兼容逻辑。
      reportTime: origin == _originWhews
          ? _parseTime(data['reportTime'] ?? data['updateTime'], 8)
          : _addMinutes(originTime, 5),
      magnitude: _parseDouble(data['magnitude'] ?? data['mag']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(_parseDouble(data['depth']) ?? -1, 8),
      lat: _parseDouble(data['latitude'] ?? data['lat']) ?? 0,
      lng: _parseDouble(data['longitude'] ?? data['lon']) ?? 0,
      warnArea: CwaReportIntensities.toWarnArea(data),
    );
  }

  static UnifiedQuakeData? _cencEqlist(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final rawReviewType =
        data['reviewType'] as String? ?? data['type'] as String?;
    final reviewType = rawReviewType == '正式测定'
        ? 'reviewed'
        : (rawReviewType == '自动测定' ? 'automatic' : rawReviewType);
    final reviewLabel = reviewType == 'reviewed'
        ? '正式测定'
        : reviewType == 'automatic'
        ? '自动测定'
        : '';
    final intensityRaw = _parseDouble(
      data['maxIntensity'] ?? data['intensity'],
    );
    final magnitude =
        _parseDouble(data['magnitude'] ?? data['Magnitude']) ?? -1;
    final depth = _parseDouble(data['depth'] ?? data['Depth']) ?? -1;
    final originTime = _parseTime(
      (data['originTime'] ?? data['shockTime'] ?? data['time']) as String?,
      8,
    );
    final lat = _parseDouble(data['latitude'] ?? data['Latitude']) ?? 0;
    final lng = _parseDouble(data['longitude'] ?? data['Longitude']) ?? 0;
    final reportTime = origin == 0
        ? _parseTime(data['ReportTime'] as String?, 8)
        : _parseFirstValidTime(
            [data['createTime'], data['updateTime'], data['ReportTime']],
            8,
          );

    String maxIntensityStr;
    String className;
    final rawIntensityText = _stringValue(
      data['maxIntensity'] ?? data['intensity'],
    );
    if (origin == _originWhews) {
      maxIntensityStr = rawIntensityText?.isNotEmpty == true
          ? rawIntensityText!
          : _whewsFallbackIntensity(magnitude, depth);
      className = _setClassName(maxIntensityStr, false, false);
    } else if (intensityRaw != null && intensityRaw > 0) {
      maxIntensityStr = intensityRaw.toStringAsFixed(1);
      className = _setClassName(maxIntensityStr, false, false);
    } else {
      final calcIntensity = _calcIntensity(magnitude, depth);
      maxIntensityStr = calcIntensity > 0
          ? calcIntensity.toStringAsFixed(1)
          : '-';
      className = _setClassName(maxIntensityStr, false, false);
    }

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: _cencInfoEventId(data, originTime, lat, lng),
      isEew: false,
      timeZone: 8,
      titleText: '中国地震台网地震信息',
      reportNumText: reviewLabel,
      useShindo: false,
      maxIntensity: maxIntensityStr,
      className: className,
      hypocenter:
          '${data['location'] ?? data['placeName'] ?? data['HypoCenter'] ?? ''}',
      originTime: originTime,
      // 参照 kanameishi: Wolfx(origin=0) 用 ReportTime，FAN(origin=1) 用 createTime
      reportTime: reportTime ?? originTime,
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, 8),
      lat: lat,
      lng: lng,
    );
  }

  static String _cencInfoEventId(
    Map<String, dynamic> data,
    DateTime? originTime,
    double lat,
    double lng,
  ) {
    final eventId = '${data['eventId'] ?? data['EventID'] ?? ''}'.trim();
    if (eventId.isNotEmpty) return eventId;

    // Wolfx cenc_eqlist 没有稳定 eventId；md5 是更新校验，不能作为事件身份。
    // 用发震时间 + 坐标锁定同一地震，避免 automatic/reviewed md5 变化导致重复事件。
    final timeKey =
        originTime?.toIso8601String() ??
        '${data['originTime'] ?? data['shockTime'] ?? data['time'] ?? ''}';
    final latKey = lat.toStringAsFixed(3);
    final lngKey = lng.toStringAsFixed(3);
    if (timeKey.trim().isNotEmpty && (lat != 0 || lng != 0)) {
      return 'cenc_${timeKey}_${latKey}_$lngKey';
    }

    final location = '${data['location'] ?? data['placeName'] ?? ''}'.trim();
    final magnitude = '${data['magnitude'] ?? data['Magnitude'] ?? ''}'.trim();
    if (timeKey.trim().isNotEmpty && location.isNotEmpty) {
      return 'cenc_${timeKey}_${location}_M$magnitude';
    }

    return '${data['md5'] ?? data['ID'] ?? ''}';
  }

  static UnifiedQuakeData? _kmaEqlist(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final rawIntensityText = _stringValue(data['maxIntensity']);
    final intensityRaw = _parseIntensityValue(data['maxIntensity']);
    final magnitude = _parseDouble(data['magnitude']) ?? -1;
    final depth = _parseDouble(data['depth']) ?? -1;
    final timeZone = origin == _originWhews ? 8 : 9;
    final latitude = _parseDouble(data['latitude']);
    final longitude = _parseDouble(data['longitude']);

    String maxIntensityStr;
    String className;
    if (origin == _originWhews) {
      maxIntensityStr = rawIntensityText?.isNotEmpty == true
          ? rawIntensityText!
          : _whewsFallbackIntensity(magnitude, depth);
      className = _setClassName(maxIntensityStr, false, false);
    } else if (intensityRaw != null && intensityRaw > 0) {
      maxIntensityStr = intensityRaw.toStringAsFixed(1);
      className = _setClassName(maxIntensityStr, false, false);
    } else {
      final calcIntensity = _calcIntensity(magnitude, depth);
      maxIntensityStr = calcIntensity > 0
          ? calcIntensity.toStringAsFixed(1)
          : '-';
      className = _setClassName(maxIntensityStr, false, false);
    }

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      timeZone: timeZone,
      titleText: '기상청 지진정보${_reviewSuffix(data['reviewType'] as String?)}',
      reportNumText: '',
      useShindo: false,
      maxIntensity: maxIntensityStr,
      className: className,
      hypocenter: kmaDisplayLocation(
        '${data['location'] ?? ''}',
        latitude,
        longitude,
      ),
      originTime: _parseTime(data['originTime'] ?? data['shockTime'], timeZone),
      reportTime: _parseTime(
        origin == _originWhews
            ? data['reportTime'] ?? data['updateTime']
            : data['createTime'],
        timeZone,
      ),
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, timeZone, japanese: false),
      lat: latitude ?? 0,
      lng: longitude ?? 0,
    );
  }

  static UnifiedQuakeData? _usgsEqlist(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final intensityRaw = _parseDouble(data['maxIntensity']);
    final magnitude = _parseDouble(data['magnitude']) ?? -1;
    final depth = _parseDouble(data['depth']) ?? -1;
    final timeZone = origin == _originWolfx ? QuakeTime.systemTimeZoneHours : 8;

    String maxIntensityStr;
    String className;
    final rawIntensityText = _stringValue(data['maxIntensity']);
    if (origin == _originWhews) {
      // USGS can send zero when there is no usable maximum MMI. It must not
      // become Roman I. Apply the existing information-card CSIS estimate,
      // exactly as for a missing intensity; keep the original source payload.
      final reportedIntensity = parseReportedIntensity(data['maxIntensity']);
      maxIntensityStr = reportedIntensity != null && reportedIntensity > 0
          ? rawIntensityText!
          : magnitude.isFinite && depth.isFinite
          ? _whewsFallbackIntensity(magnitude, depth)
          : '-';
      className = _setClassName(maxIntensityStr, false, false);
    } else if (intensityRaw != null && intensityRaw > 0) {
      maxIntensityStr = intensityRaw.toStringAsFixed(1);
      className = _setClassName(maxIntensityStr, false, false);
    } else {
      final calcIntensity = _calcIntensity(magnitude, depth);
      maxIntensityStr = calcIntensity > 0
          ? calcIntensity.toStringAsFixed(1)
          : '-';
      className = _setClassName(maxIntensityStr, false, false);
    }

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      timeZone: timeZone,
      titleText: 'USGS 地震情报${_reviewSuffix(data['reviewType'] as String?)}',
      reportNumText: '',
      useShindo: false,
      maxIntensity: maxIntensityStr,
      className: className,
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, timeZone),
      // FAN API: USGS 有 updateTime，没有 createTime，fallback 到 shockTime
      reportTime:
          _parseTime(data['updateTime'] as String?, timeZone) ??
          _parseTime(data['shockTime'] as String?, timeZone),
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, timeZone, japanese: false),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
    );
  }

  static UnifiedQuakeData? _fssnEqlist(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final intensityRaw = _parseDouble(data['maxIntensity']);
    final magnitude = _parseDouble(data['magnitude']) ?? -1;
    final depth = _parseDouble(data['depth']) ?? -1;

    String maxIntensityStr;
    String className;
    if (intensityRaw != null && intensityRaw > 0) {
      maxIntensityStr = intensityRaw.toStringAsFixed(1);
      className = _setClassName(maxIntensityStr, false, false);
    } else {
      final calcIntensity = _calcIntensity(magnitude, depth);
      maxIntensityStr = calcIntensity > 0
          ? calcIntensity.toStringAsFixed(1)
          : '-';
      className = _setClassName(maxIntensityStr, false, false);
    }

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      timeZone: 8,
      titleText: 'FSSN 地震情报${_reviewSuffix(data['reviewType'] as String?)}',
      reportNumText: '',
      useShindo: false,
      maxIntensity: maxIntensityStr,
      className: className,
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, 8),
      // FAN API: FSSN 没有 createTime，fallback 到 shockTime
      reportTime:
          _parseTime(data['createTime'] as String?, 8) ??
          _parseTime(data['shockTime'] as String?, 8),
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, 8),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 独立信息源（仅 FAN）
  // ═══════════════════════════════════════════════════════════════════════════

  static UnifiedQuakeData? _hko(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: '香港天文台地震情报${_hkoTitleSuffix(data)}',
    timeZone: 8,
  );

  static UnifiedQuakeData? _emsc(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: 'EMSC 地震情报',
    // WHEWS/FAN fields follow FAN_API's UTC+8 contract. Direct EMSC uses
    // ISO instants and is localized to the device by _parseTime.
    timeZone: origin == _originWolfx ? QuakeTime.systemTimeZoneHours : 8,
  )?.copyWith(useSourceTimeForExpiry: origin == _originWolfx);

  static UnifiedQuakeData? _bcsf(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: 'BCSF 地震情报',
    timeZone: 8,
  );

  static UnifiedQuakeData? _gfz(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: 'GFZ 地震信息',
    timeZone: 8,
  );

  static UnifiedQuakeData? _usp(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: 'USP 地震信息',
    timeZone: 8,
  );

  static UnifiedQuakeData? _geonet(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _whewsGenericInfo('geonet', data)!.copyWith(
    origin: origin,
    sourcePayload: Map<String, dynamic>.unmodifiable(data),
  );

  static UnifiedQuakeData? _ningxia(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: '宁夏地震局地震信息',
    timeZone: 8,
  );

  static UnifiedQuakeData? _guangxi(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: '广西地震局地震信息',
    timeZone: 8,
  );

  static UnifiedQuakeData? _shanxi(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: '山西地震局地震信息',
    timeZone: 8,
  );

  static UnifiedQuakeData? _beijing(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: '北京地震局地震信息',
    timeZone: 8,
  );

  static UnifiedQuakeData? _yunnan(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) => _genericInfo(
    source: source,
    origin: origin,
    data: data,
    title: '云南地震局地震信息',
    timeZone: 8,
  );

  static UnifiedQuakeData? _fssnCmt(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      timeZone: 8,
      titleText: 'FSSN 地震矩心矩张量解',
      reportNumText: '',
      useShindo: false,
      maxIntensity: '-',
      className: 'gray',
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, 8),
      // FAN API: FSSN-CMT 没有 createTime，fallback 到 shockTime
      reportTime:
          _parseTime(data['createTime'] as String?, 8) ??
          _parseTime(data['shockTime'] as String?, 8),
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(_parseDouble(data['depth']) ?? -1, 8),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
      nodalPlane1: data['nodalPlane1']?.toString(),
      nodalPlane2: data['nodalPlane2']?.toString(),
      // FAN API 推送的 fssn-cmt 含 centroidDepth 字段，之前未解析，此处补全
      centroidDepth: _parseDouble(data['centroidDepth']),
      momentTensor: _cmtMomentTensor(data),
      cmtMetadata: _cmtMetadata(data),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // CENC 震源机制解（CMT）
  // ═══════════════════════════════════════════════════════════════════════════

  /// CENC 大震震源机制 CMT 产品适配器
  ///
  /// 数据来源：data.earthquake.cn 大震震源机制 CMT 产品（HTML 表格，由
  /// [CencCmtService] 轮询并解析为 Map）。包含断层面参数、矩心深度、
  /// 速报震级等字段。自动产出与人工复核两套目录由 Service 合并，
  /// 人工复核优先；通过 [reviewType] 区分，[reportNumText] 显示
  /// "自动测定"/"正式测定"。
  ///
  /// 字段说明：
  /// - [depth]：震源深度（速报值），用于 UI 显示与烈度估算
  /// - [centroidDepth]：矩心深度（CMT 反演值），用于 beachball 下方标注
  static UnifiedQuakeData? _cencCmt(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final reviewType = data['reviewType']?.toString() ?? '';
    final reportNumText = reviewType == 'reviewed'
        ? '正式'
        : reviewType == 'automatic'
        ? '自动'
        : '';
    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      timeZone: 8,
      titleText: 'CENC 地震矩心矩张量解',
      reportNumText: reportNumText,
      useShindo: false,
      maxIntensity: '-',
      className: 'gray',
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, 8),
      reportTime: _parseTime(data['reportTime'] as String?, 8),
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(_parseDouble(data['depth']) ?? -1, 8),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
      nodalPlane1: data['nodalPlane1']?.toString(),
      nodalPlane2: data['nodalPlane2']?.toString(),
      centroidDepth: _parseDouble(data['centroidDepth']),
      momentTensor: _cmtMomentTensor(data),
      cmtMetadata: _cmtMetadata(data),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // USGS 震源机制解（CMT）
  // ═══════════════════════════════════════════════════════════════════════════

  /// USGS 矩心矩张量解（CMT）适配器
  ///
  /// 数据来源：USGS FDSN API 的 moment-tensor 产品（由 [UsgsCmtService]
  /// 轮询并解析为 Map）。包含断层面参数、矩心深度、Mw 矩震级等字段。
  /// 通过 [reviewType] 区分 reviewed/automatic，[reportNumText] 显示
  /// "正式测定"/"自动测定"。
  ///
  /// 字段说明：
  /// - [depth]：震源深度（feature.geometry.coordinates[2]），用于 UI 显示与烈度估算
  /// - [centroidDepth]：矩心深度（derived-depth），用于 beachball 下方标注
  static UnifiedQuakeData? _usgsCmt(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final timeZone = QuakeTime.systemTimeZoneHours;
    final reviewType = data['reviewType']?.toString() ?? '';
    final reportNumText = reviewType == 'reviewed'
        ? '正式'
        : reviewType == 'automatic'
        ? '自动'
        : '';
    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      timeZone: timeZone,
      titleText: 'USGS 地震矩心矩张量解',
      reportNumText: reportNumText,
      useShindo: false,
      maxIntensity: '-',
      className: 'gray',
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, timeZone),
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(
        _parseDouble(data['depth']) ?? -1,
        timeZone,
        japanese: false,
      ),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
      nodalPlane1: data['nodalPlane1']?.toString(),
      nodalPlane2: data['nodalPlane2']?.toString(),
      centroidDepth: _parseDouble(data['centroidDepth']),
      momentTensor: _cmtMomentTensor(data),
      cmtMetadata: _cmtMetadata(data),
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // JMA 震源机制解（CMT）
  // ═══════════════════════════════════════════════════════════════════════════

  /// JMA CMT 解（精査後）适配器
  ///
  /// 数据来源：気象庁 CMT 解リスト（HTML 表格，由 [JmaCmtService]
  /// 轮询并解析为 Map）。仅人工复核（精査後），翌日以后发布。
  /// 包含断层面参数、Mw 矩震级等字段。列表页无矩心深度（留空）。
  // Only the independent JMA CMT direct-catalogue candidate uses this
  // projection. The shared host models are constructed from Rust-selected facts.
  static UnifiedQuakeData _nativeJmaCmt(
    String source, Map<String, dynamic> raw, int origin,
  ) {
    final clockText = raw['originTime'] as String?;
    final p = NativeJmaCmtList.product({...raw, 'originTime': clockText});
    final depth = p['depth'] as double;
    if (p['legacyBadDepth'] == true) depth.toInt(); // Preserve the old error.
    DateTime? materializeClock(Object? wire) {
      if (wire is! Map || wire['civil'] is! List) return null;
      final c = (wire['civil'] as List).cast<int>();
      if (wire['normalizeUtc'] != true) {
        return DateTime(c[0], c[1], c[2], c[3], c[4], c[5], c[6] ~/ 1000, c[6] % 1000);
      }
      final normalized = DateTime.utc(c[0], c[1], c[2], c[3], c[4], c[5], c[6] ~/ 1000, c[6] % 1000);
      return DateTime(
        normalized.year, normalized.month, normalized.day, normalized.hour,
        normalized.minute, normalized.second, normalized.millisecond, normalized.microsecond,
      );
    }
    final n = (p['tensorNed'] as List?)?.cast<double>();
    final m = p['metadata'] as Map<String, dynamic>?;
    final rawTensor = m?['rawMomentTensor'] as Map?;
    return UnifiedQuakeData(
      source: source, origin: origin, eventId: p['eventId'] as String,
      isEew: p['isEew'] as bool, timeZone: p['timeZone'] as int,
      titleText: p['titleText'] as String, reportNumText: p['reportNumText'] as String,
      useShindo: p['useShindo'] as bool, maxIntensity: p['maxIntensity'] as String,
      className: p['className'] as String, hypocenter: p['hypocenter'] as String,
      originTime: materializeClock(p['clock']), magnitude: p['magnitude'] as double,
      depth: depth, depthText: p['depthText'] as String, lat: p['latitude'] as double,
      lng: p['longitude'] as double, nodalPlane1: p['nodalPlane1'] as String?,
      nodalPlane2: p['nodalPlane2'] as String?, centroidDepth: p['centroidDepth'] as double?,
      momentTensor: n == null ? null : CmtMomentTensor(
        mnn: n[0], mee: n[1], mdd: n[2], mne: n[3], mnd: n[4], med: n[5],
      ),
      cmtMetadata: m == null ? null : CmtSolutionMetadata(
        centroidTime: m['centroidTime'] as String?,
        centroidLatitude: m['centroidLatitude'] as double?,
        centroidLongitude: m['centroidLongitude'] as double?,
        scalarMoment: m['scalarMoment'] as String?,
        scalarMomentExponent: m['scalarMomentExponent'] as int?,
        scalarMomentUnit: m['scalarMomentUnit'] as String?,
        varianceReduction: m['varianceReduction'] as double?,
        stationCount: m['stationCount'] as int?,
        nonDoubleCoupleRatio: m['nonDoubleCoupleRatio'] as double?,
        doubleCoupleRatio: m['doubleCoupleRatio'] as double?,
        rawMomentTensor: rawTensor == null ? null : Map<String, String>.unmodifiable(rawTensor),
        momentTensorConvention: m['momentTensorConvention'] as String?,
      ),
    );
  }


  static UnifiedQuakeData? _jmaCmt(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      timeZone: 9,
      titleText: 'JMA 地震矩心矩张量解',
      reportNumText: '',
      useShindo: false,
      maxIntensity: '-',
      className: 'gray',
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, 9),
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(_parseDouble(data['depth']) ?? -1, 9),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
      nodalPlane1: data['nodalPlane1']?.toString(),
      nodalPlane2: data['nodalPlane2']?.toString(),
      centroidDepth: _parseDouble(data['centroidDepth']),
      momentTensor: _cmtMomentTensor(data),
      cmtMetadata: _cmtMetadata(data),
    );
  }

  /// F-net CMT 解（震源机制解）适配器
  ///
  /// 数据来源：防災科学技術研究所 F-net 地震のメカニズム情報
  /// （HTML 表格，由 [FnetCmtService] 轮询并解析为 Map）。
  /// 震后约10分钟自动发布，工作日人工复核。
  /// 两步获取：列表页(sret.php)获取基本参数，详细页(tdmt.php)获取断层面参数和日文区域名。
  /// 时间为 UT（UTC），status_color_2=自动, status_color_1=正式。
  static UnifiedQuakeData? _fnetCmt(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final reviewType = data['reviewType']?.toString() ?? 'auto';
    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      // F-net raw origin time is UT, but the CMT UI follows the Japanese
      // NIED catalog display convention (UTC+9).
      timeZone: 9,
      titleText: 'F-net 地震矩心矩张量解',
      reportNumText: reviewType == 'reviewed' ? '正式' : '自动',
      useShindo: false,
      maxIntensity: '-',
      className: 'gray',
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, 9),
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(_parseDouble(data['depth']) ?? -1, 9),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
      nodalPlane1: data['nodalPlane1']?.toString(),
      nodalPlane2: data['nodalPlane2']?.toString(),
      centroidDepth: _parseDouble(data['centroidDepth']),
      momentTensor: _cmtMomentTensor(data),
      cmtMetadata: _cmtMetadata(data),
    );
  }

  /// Hi-net AQUA CMT 解适配器
  ///
  /// 数据来源：防災科学技術研究所 Hi-net AQUA 震源メカニズム解カタログ
  /// （HTML 表格，由 [HinetAquaCmtService] 轮询并解析为 Map）。
  /// 震后约100-600秒自动发布。
  /// 目录页包含完整 CMT 参数：断层面参数、日文区域名、矩心深度、Mw。
  /// 时间为 JST，已由 Service 转换为 UTC。
  static UnifiedQuakeData? _hinetAquaCmt(
    String source,
    Map<String, dynamic> data,
    int origin,
  ) {
    final reviewType = data['reviewType']?.toString() ?? 'auto';
    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: '${data['eventId'] ?? ''}',
      isEew: false,
      timeZone: 9,
      titleText: 'Hi-net AQUA 地震矩心矩张量解',
      reportNumText: reviewType == 'reviewed' ? '正式' : '自动',
      useShindo: false,
      maxIntensity: '-',
      className: 'gray',
      hypocenter: '${data['location'] ?? ''}',
      originTime: _parseTime(data['originTime'] as String?, 9),
      magnitude: _parseDouble(data['magnitude']) ?? -1,
      depth: _parseDouble(data['depth']) ?? -1,
      depthText: _formatDepthText(_parseDouble(data['depth']) ?? -1, 9),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
      nodalPlane1: data['nodalPlane1']?.toString(),
      nodalPlane2: data['nodalPlane2']?.toString(),
      centroidDepth: _parseDouble(data['centroidDepth']),
      momentTensor: _cmtMomentTensor(data),
      cmtMetadata: _cmtMetadata(data),
    );
  }

  static CmtMomentTensor? _cmtMomentTensor(Map<String, dynamic> data) {
    final raw = data['momentTensor'];
    if (raw is! Map) return null;
    switch (data['momentTensorConvention']?.toString()) {
      case 'rtp':
        return CmtMomentTensor.fromRtpMap(raw);
      case 'ned':
        return CmtMomentTensor.fromNedMap(raw);
      default:
        return null;
    }
  }

  static CmtSolutionMetadata? _cmtMetadata(Map<String, dynamic> data) {
    final raw = data['cmtMetadata'];
    final metadata = raw is Map
        ? Map<String, dynamic>.from(raw)
        : <String, dynamic>{};
    final rawTensor = data['momentTensor'];
    if (rawTensor is Map) {
      metadata['rawMomentTensor'] = rawTensor;
      metadata['momentTensorConvention'] = data['momentTensorConvention']
          ?.toString();
    }
    return metadata.isEmpty ? null : CmtSolutionMetadata.fromMap(metadata);
  }
  // ═══════════════════════════════════════════════════════════════════════════

  static UnifiedQuakeData? _genericInfo({
    required String source,
    required int origin,
    required Map<String, dynamic> data,
    required String title,
    required int timeZone,
  }) {
    final intensityRaw = _parseDouble(data['maxIntensity']);
    final magnitude =
        _parseDouble(data['magnitude'] ?? data['magnitudel']) ?? -1;
    final depth = _parseDouble(data['depth']) ?? -1;
    final eventId =
        _stringValue(data['eventId'] ?? data['id'] ?? data['ID']) ?? '';
    final location =
        _stringValue(
          data['location'] ??
              data['placeName'] ??
              data['HypoCenter'] ??
              data['title'],
        ) ??
        '';
    final originTimeText = _stringValue(
      data['originTime'] ?? data['shockTime'] ?? data['time'],
    );
    final reportTime = _parseFirstValidTime(
      [data['createTime'], data['updateTime'], data['reportTime']],
      timeZone,
    );

    String maxIntensityStr;
    String className;
    final rawIntensityText = _stringValue(data['maxIntensity']);
    if (origin == _originWhews) {
      maxIntensityStr = rawIntensityText?.isNotEmpty == true
          ? rawIntensityText!
          : _whewsFallbackIntensity(magnitude, depth);
      className = _setClassName(maxIntensityStr, false, false);
    } else if (intensityRaw != null && intensityRaw > 0) {
      maxIntensityStr = intensityRaw.toStringAsFixed(1);
      className = _setClassName(maxIntensityStr, false, false);
    } else {
      final calcIntensity = source == 'emsc'
          ? _calcEmscFallbackIntensity(magnitude, depth)
          : _calcIntensity(magnitude, depth);
      maxIntensityStr = calcIntensity != null && calcIntensity > 0
          ? calcIntensity.toStringAsFixed(1)
          : '-';
      className = _setClassName(maxIntensityStr, false, false);
    }

    return UnifiedQuakeData(
      source: source,
      origin: origin,
      eventId: eventId,
      isEew: false,
      timeZone: timeZone,
      titleText: title,
      reportNumText: '',
      useShindo: false,
      maxIntensity: maxIntensityStr,
      className: className,
      hypocenter: location,
      originTime: _parseTime(originTimeText, timeZone),
      reportTime: reportTime,
      magnitude: magnitude,
      depth: depth,
      depthText: _formatDepthText(depth, timeZone, japanese: false),
      lat: _parseDouble(data['latitude']) ?? 0,
      lng: _parseDouble(data['longitude']) ?? 0,
    );
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 辅助方法
  // ═══════════════════════════════════════════════════════════════════════════

  /// 给 DateTime 加指定分钟数（参照 kanameishi CWA 的 shockTime + 5min）
  static DateTime? _addMinutes(DateTime? dt, int minutes) {
    return dt?.add(Duration(minutes: minutes));
  }

  static String _setClassName(
    String? intensityStr,
    bool useShindo,
    bool isCanceled,
  ) {
    if (isCanceled) return 'dark-gray';

    if (useShindo && intensityStr != null) {
      final num = _jmaShindoToNum(intensityStr);
      return _intensityToClassName(num, useShindo: true);
    }

    final val =
        _parseIntensityValue(intensityStr) ??
        parseReportedIntensityRange(intensityStr)?.upper;
    if (val == null) return 'gray';
    return _intensityToClassName(val, useShindo: false);
  }

  static String _intensityToClassName(
    double intensity, {
    bool useShindo = false,
  }) => intensityClassName(intensity, useShindo: useShindo);

  static double _jmaShindoToNum(String shindo) {
    final trimmed = shindo.trim();
    switch (trimmed) {
      case '0':
        return 0;
      case '1':
        return 1.0;
      case '2':
        return 2.0;
      case '3':
        return 3.0;
      case '4':
        return 4.0;
      case '5':
        return 5.0;
      case '5弱':
      case '5-':
        return 5.0;
      case '5強':
      case '5强':
      case '5+':
        return 5.5;
      case '6':
        return 6.0;
      case '6弱':
      case '6-':
        return 6.0;
      case '6強':
      case '6强':
      case '6+':
        return 6.5;
      case '7':
        return 7.0;
      default:
        final cleaned = trimmed
            .replaceAll('強', '+')
            .replaceAll('强', '+')
            .replaceAll('弱', '-')
            .replaceAll('−', '-')
            .replaceAll('＋', '+')
            .replaceAll('級', '');
        switch (cleaned) {
          case '5-':
            return 5.0;
          case '5+':
            return 5.5;
          case '6-':
            return 6.0;
          case '6+':
            return 6.5;
          default:
            return 0;
        }
    }
  }

  static String _normalizeJmaShindo(String? shindo) {
    if (shindo == null || shindo.isEmpty) return '-';
    final trimmed = shindo.trim();
    if (_isUnknownJmaShindo(trimmed)) return '-';
    if (trimmed == '0') return '0';
    if (trimmed == '1') return '1';
    if (trimmed == '2') return '2';
    if (trimmed == '3') return '3';
    if (trimmed == '4') return '4';
    if (trimmed == '5') return '5';
    if (trimmed == '5弱' || trimmed == '5-' || trimmed == '5−') return '5-';
    if (trimmed == '5強' ||
        trimmed == '5强' ||
        trimmed == '5+' ||
        trimmed == '5＋') {
      return '5+';
    }
    if (trimmed == '6') return '6';
    if (trimmed == '6弱' || trimmed == '6-' || trimmed == '6−') return '6-';
    if (trimmed == '6強' ||
        trimmed == '6强' ||
        trimmed == '6+' ||
        trimmed == '6＋') {
      return '6+';
    }
    if (trimmed == '7') return '7';
    final cleaned = trimmed
        .replaceAll('強', '+')
        .replaceAll('强', '+')
        .replaceAll('弱', '-')
        .replaceAll('−', '-')
        .replaceAll('＋', '+')
        .replaceAll('級', '');
    if (cleaned == '5-') return '5-';
    if (cleaned == '5+') return '5+';
    if (cleaned == '6-') return '6-';
    if (cleaned == '6+') return '6+';
    return shindo;
  }

  static String? _stringValue(Object? value) {
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  // 四川、福建报文将报号作为 "_<report>" 后缀附在事件 ID 上。
  static String _regionalEewBaseEventId(Map<String, dynamic> data) {
    final eventId = _stringValue(data['EventID'] ?? data['eventId']) ?? '';
    return eventId.split('_').first;
  }

  static bool _isUnknownJmaShindo(String? shindo) {
    if (shindo == null) return true;
    return _isInvestigatingText(shindo);
  }

  static bool _isInvestigatingText(String text) {
    final s = text.trim().toLowerCase();
    if (s.isEmpty) return true;
    return s == '-' ||
        s == '不明' ||
        s == '不詳' ||
        s == '調査中' ||
        s == '调查中' ||
        s == '震度調査中' ||
        s == '震度调查中' ||
        s == 'unknown';
  }

  static String _trainPrefix(Map<String, dynamic> data) {
    if (data['isTraining'] == true) return '【訓練】';
    return '';
  }

  static bool _isCwaWarn(String? shindoText) {
    if (shindoText == null || shindoText.isEmpty) return false;
    if (shindoText == 'Cancel' || shindoText == 'なし') return false;
    final num = _jmaShindoToNum(shindoText);
    return num >= 5.0;
  }

  static String _hkoTitleSuffix(Map<String, dynamic> data) {
    final verify = data['verify']?.toString();
    if (verify == 'Y' || verify == '已核实') return '已核实';
    if (verify == 'N' || verify == '待核实') return '待核实';
    return '';
  }

  static String _reviewSuffix(String? reviewType) {
    if (reviewType == 'reviewed' || reviewType == '正式测定') return '正式测定';
    if (reviewType == 'automatic' || reviewType == '自动测定') return '自动测定';
    return '';
  }

  static DateTime? _parseFirstValidTime(
    Iterable<dynamic> candidates,
    int timeZone,
  ) {
    for (final candidate in candidates) {
      if (candidate == null) continue;
      if (candidate is String && candidate.trim().isEmpty) continue;
      final parsed = _parseTime(candidate, timeZone);
      if (parsed != null) return parsed;
    }
    return null;
  }

  static dynamic _firstValidTimeCandidate(
    Iterable<dynamic> candidates,
    int timeZone,
  ) {
    for (final candidate in candidates) {
      if (candidate == null) continue;
      if (candidate is String && candidate.trim().isEmpty) continue;
      if (_parseTime(candidate, timeZone) != null) return candidate;
    }
    return null;
  }

  static double? _parseDouble(dynamic value) {
    if (value == null) return null;
    if (value is double) return value;
    if (value is int) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }

  static double? _parseIntensityValue(dynamic value) {
    final numeric = _parseDouble(value);
    if (numeric != null) return numeric;
    final text = value?.toString().trim().toUpperCase() ?? '';
    if (text.isEmpty) return null;
    final normalized = text.replaceFirst(RegExp(r'^MMI\s*'), '').trim();
    const romanLevels = <String, double>{
      'I': 1,
      'II': 2,
      'III': 3,
      'IV': 4,
      'V': 5,
      'VI': 6,
      'VII': 7,
      'VIII': 8,
      'IX': 9,
      'X': 10,
      'XI': 11,
      'XII': 12,
      'Ⅰ': 1,
      'Ⅱ': 2,
      'Ⅲ': 3,
      'Ⅳ': 4,
      'Ⅴ': 5,
      'Ⅵ': 6,
      'Ⅶ': 7,
      'Ⅷ': 8,
      'Ⅸ': 9,
      'Ⅹ': 10,
      'Ⅺ': 11,
      'Ⅻ': 12,
    };
    return romanLevels[normalized];
  }

  static double? parseReportedIntensity(dynamic value) {
    final intensity = _parseIntensityValue(value);
    return intensity != null &&
            intensity.isFinite &&
            intensity >= 0 &&
            intensity <= 12
        ? intensity
        : null;
  }

  /// Parses an explicitly reported intensity range such as "6-6.5" or "5-5.5"
  /// (e.g. GSRAS original reports) so it is preserved verbatim instead of
  /// being overwritten by a local CSIS estimate.
  static ({String text, double upper})? parseReportedIntensityRange(
    dynamic value,
  ) {
    if (value == null) return null;
    final text = value.toString().trim();
    if (text.isEmpty) return null;
    final match = RegExp(
      r'^([^\s\-–—~～]+)\s*[\-–—~～]\s*([^\s\-–—~～]+)$',
    ).firstMatch(text);
    if (match == null) return null;
    final lowStr = match.group(1)!;
    final highStr = match.group(2)!;
    final low = parseReportedIntensity(lowStr);
    final high = parseReportedIntensity(highStr);
    if (low == null || high == null || low <= 0 || high <= 0 || low > high) {
      return null;
    }
    return (text: '$lowStr-$highStr', upper: high);
  }

  // Only the new WHEWS EEW contract uses these aliases. Keep FAN/Wolfx intact.
  static double? _whewsReportedEewIntensity(Map<String, dynamic> data) {
    for (final key in const [
      'maxIntensity',
      'epiIntensity',
      'maxMMI',
      'maxMmi',
      'maxMmiLabel',
      'intensity',
    ]) {
      final value = parseReportedIntensity(data[key]);
      if (value != null) return value;
    }
    return null;
  }

  static int? _positiveReportNumber(Object? value) {
    if (value is double &&
        (!value.isFinite || value != value.truncateToDouble())) {
      return null;
    }
    final number = _parseInt(value);
    return number != null && number > 0 ? number : null;
  }

  static int? _parseInt(dynamic value) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is double) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  /// Read only publication fields actually used by the supported feed schemas.
  /// Older history snapshots may predate publication-time normalization.
  static DateTime? savedReportTime(Map<String, dynamic> payload, int timeZone) {
    var body = payload;
    if (body['Data'] is Map) {
      body = Map<String, dynamic>.from(body['Data'] as Map);
    } else if (body['data'] is Map) {
      body = Map<String, dynamic>.from(body['data'] as Map);
    }
    final issue = body['issue'];
    return _parseTime(
      body['ReportTime'] ??
          body['reportTime'] ??
          body['AnnouncedTime'] ??
          body['createTime'] ??
          body['updateTime'] ??
          (issue is Map ? issue['time'] : null),
      timeZone,
    );
  }

  static DateTime? _parseTime(dynamic value, int timeZoneOffset) {
    if (value == null) return null;
    if (value is num) {
      final milliseconds = value.abs() >= 100000000000
          ? value.toInt()
          : (value * 1000).toInt();
      final utc = DateTime.fromMillisecondsSinceEpoch(
        milliseconds,
        isUtc: true,
      );
      final sourceClock = utc.add(Duration(hours: timeZoneOffset));
      return DateTime(
        sourceClock.year,
        sourceClock.month,
        sourceClock.day,
        sourceClock.hour,
        sourceClock.minute,
        sourceClock.second,
        sourceClock.millisecond,
        sourceClock.microsecond,
      );
    }
    final timeStr = value.toString().trim();
    if (timeStr.isEmpty) return null;
    final normalized = timeStr.replaceAll('/', '-');
    if (RegExp(r'[zZ]|[-+]\d{2}:\d{2}$').hasMatch(normalized)) {
      try {
        final parsed = DateTime.parse(normalized);
        final utc = parsed.isUtc ? parsed : parsed.toUtc();
        final sourceClock = utc.add(Duration(hours: timeZoneOffset));
        return DateTime(
          sourceClock.year,
          sourceClock.month,
          sourceClock.day,
          sourceClock.hour,
          sourceClock.minute,
          sourceClock.second,
          sourceClock.millisecond,
          sourceClock.microsecond,
        );
      } catch (_) {
        return null;
      }
    }
    final match = RegExp(
      r'^(\d{4})-(\d{1,2})-(\d{1,2})(?:[ T](\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:\.(\d+))?)?)?',
    ).firstMatch(normalized);
    if (match != null) {
      var millisecond = 0;
      final fraction = match.group(7);
      if (fraction != null && fraction.isNotEmpty) {
        final padded = fraction.padRight(3, '0').substring(0, 3);
        millisecond = int.parse(padded);
      }
      return DateTime(
        int.parse(match.group(1)!),
        int.parse(match.group(2)!),
        int.parse(match.group(3)!),
        int.parse(match.group(4) ?? '0'),
        int.parse(match.group(5) ?? '0'),
        int.parse(match.group(6) ?? '0'),
        millisecond,
      );
    }
    try {
      final parsed = DateTime.parse(normalized);
      return DateTime(
        parsed.year,
        parsed.month,
        parsed.day,
        parsed.hour,
        parsed.minute,
        parsed.second,
        parsed.millisecond,
        parsed.microsecond,
      );
    } catch (_) {
      return null;
    }
  }

  static String _formatDepthText(
    double depth,
    int timeZone, {
    bool? japanese,
  }) {
    if (depth < 0) return '';
    final useJapanese = japanese ?? (timeZone == 9);
    if (useJapanese && depth == 0) return '深さ: ごく浅い';
    if (useJapanese) return '深さ: ${depth.toInt()}km';
    return '深度: ${depth.toInt()}km';
  }

  // EMSC display is projected before this fallback, but a zero or missing
  // projected value still reaches the legacy estimate. Keep the same series
  // for converging inputs without letting it hold the source callback open.
  static int? _calcEmscFallbackIntensity(double magnitude, double depth) {
    if (!magnitude.isFinite || !depth.isFinite || magnitude <= 0 || depth < 0) {
      return null;
    }
    final x = depth + 7;
    final term = (x - 1) / (x + 1);
    final termSquared = term * term;
    if (!termSquared.isFinite || termSquared >= 1) return null;
    var sum = 0.0;
    var current = term;
    var n = 1;
    // This caps computational work, not the accepted physical depth.
    const iterationBudget = 16384;
    for (var i = 0; i < iterationBudget && current.abs() > 1e-10; i++) {
      sum += current / n;
      current *= termSquared;
      n += 2;
    }
    if (!current.isFinite || current.abs() > 1e-10) return null;
    final log10Depth = (2 * sum) / _ln(10);
    final value = 0.92 + 1.63 * magnitude - 3.49 * log10Depth;
    return value.isFinite ? value.clamp(0, 12).round() : null;
  }

  static int _calcIntensity(double magnitude, double depth) {
    if (magnitude <= 0 || depth < 0) return 0;
    final val = 0.92 + 1.63 * magnitude - 3.49 * _log10(depth + 7);
    return val.clamp(0, 12).round();
  }

  // WHEWS 缺少烈度时，与 FAN/HTTP 信息源使用同一套 CSIS 估算。
  static String _whewsFallbackIntensity(double magnitude, double depth) {
    if (magnitude <= 0 || depth < 0) return '-';
    return IntensityCalculator.calcCsisLevel(
      magnitude,
      depth,
      0,
    ).toStringAsFixed(1);
  }

  static double _log10(double x) {
    if (x <= 0) return 0;
    return _ln(x) / _ln(10);
  }

  static double _ln(double x) {
    double result = 0;
    double term = (x - 1) / (x + 1);
    double termSquared = term * term;
    double current = term;
    int n = 1;
    while (current.abs() > 1e-10) {
      result += current / n;
      current *= termSquared;
      n += 2;
    }
    return 2 * result;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // 历史列表转换（参考 kanameishi setHistory）
  // ═══════════════════════════════════════════════════════════════════════════

  static List<QuakeMessage> convertWolfxJmaEqlist(Map<String, dynamic> data) {
    final catalogue = wolfx.openCatalogue();
    try {
      return _wolfxJmaRows(data, catalogue);
    } finally {
      catalogue?.close();
    }
  }

  static List<QuakeMessage> _wolfxJmaRows(
    Map<String, dynamic> data,
    wolfx.WolfxCatalogue? catalogue,
  ) {
    final items = <QuakeMessage>[];
    final keys = data.keys.where((k) => k.startsWith('No'));
    for (final key in keys) {
      final entry = data[key];
      if (entry is! Map<String, dynamic>) continue;
      final depthRaw =
          entry['depth']?.toString().replaceAll('km', '').trim() ?? '';
      final depthVal = _parseDouble(depthRaw) ?? -1;
      final shindo = entry['shindo'] as String?;
      final location = '${entry['location'] ?? ''}'.trim();
      final String? normalized;
      if (catalogue != null) {
        normalized = catalogue.shindo(shindo, location);
        if (normalized == null) continue;
      } else {
        if (_isUnknownJmaShindo(shindo) || _isInvestigatingText(location)) continue;
        normalized = _normalizeJmaShindo(shindo);
      }
      final timeFull = (entry['time_full'] ?? entry['time']) as String?;
      items.add(
        QuakeMessage(
          source: QuakeSourceType.wolfx,
          eventId: '${entry['EventID'] ?? entry['md5'] ?? ''}',
          location: location,
          magnitude: _parseDouble(entry['magnitude']) ?? -1,
          latitude: _parseDouble(entry['latitude']) ?? 0,
          longitude: _parseDouble(entry['longitude']) ?? 0,
          depth: depthVal,
          originTime: _parseTime(timeFull, 9) ?? DateTime.now(),
          jmaShindo: normalized,
          isHistory: true,
          isTest: false,
          isInfoEvent: true,
          infoTypeName: '${entry['Title'] ?? '地震情報'}',
        ),
      );
    }
    return items;
  }

  static List<QuakeMessage> convertWolfxCencEqlist(Map<String, dynamic> data) {
    final catalogue = wolfx.openCatalogue();
    try {
      return _wolfxCencRows(data, catalogue);
    } finally {
      catalogue?.close();
    }
  }

  static List<QuakeMessage> _wolfxCencRows(
    Map<String, dynamic> data,
    wolfx.WolfxCatalogue? catalogue,
  ) {
    final eventIdFor = catalogue == null
        ? _cencInfoEventId
        : catalogue.cencEventId;
    final items = <QuakeMessage>[];
    final keys = data.keys.where((k) => k.startsWith('No'));
    for (final key in keys) {
      final entry = data[key];
      if (entry is! Map<String, dynamic>) continue;
      final intensityRaw = _parseDouble(
        entry['intensity'] ?? entry['maxIntensity'],
      );
      final magnitude =
          _parseDouble(entry['magnitude'] ?? entry['Magnitude']) ?? -1;
      final depth = _parseDouble(entry['depth'] ?? entry['Depth']) ?? -1;
      final rawType =
          entry['type']?.toString() ?? entry['reviewType']?.toString() ?? '';
      final review = catalogue?.review(rawType) ?? switch (rawType) {
        '正式测定' || 'reviewed' => (type: 'reviewed', label: '正式测定'),
        '自动测定' => (type: 'automatic', label: '自动测定'),
        _ => (type: rawType, label: '自动测定'),
      };
      items.add(
        QuakeMessage(
          source: QuakeSourceType.cenc,
          eventId: eventIdFor(
            entry,
            _parseTime((entry['originTime'] ?? entry['time']) as String?, 8),
            _parseDouble(entry['latitude'] ?? entry['Latitude']) ?? 0,
            _parseDouble(entry['longitude'] ?? entry['Longitude']) ?? 0,
          ),
          location: '${entry['location'] ?? entry['placeName'] ?? ''}',
          magnitude: magnitude,
          latitude: _parseDouble(entry['latitude'] ?? entry['Latitude']) ?? 0,
          longitude:
              _parseDouble(entry['longitude'] ?? entry['Longitude']) ?? 0,
          depth: depth,
          originTime:
              _parseTime(
                (entry['originTime'] ?? entry['time']) as String?,
                8,
              ) ??
              DateTime.now(),
          maxIntensity: intensityRaw?.round() ?? 0,
          isHistory: true,
          isTest: false,
          isInfoEvent: true,
          infoTypeName: review.label,
          reviewType: review.type,
          reportTime: _parseTime(entry['ReportTime'] as String?, 8),
          timeZone: 8,
          apiTypeLabel: 'Wolfx',
        ),
      );
    }
    return items;
  }
}
