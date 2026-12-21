import 'source_http_client.dart';
import 'native_jma_ashfall.dart'
    if (dart.library.io) 'native_jma_ashfall_io.dart';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../../models/volcano_event_data.dart';

/// Reads the official JMA XML only when a current WHEWS ashfall bulletin
/// needs its structured AshInfo data. It does not run a background poller.
class JmaAshfallForecastService {
  JmaAshfallForecastService({http.Client? client, bool? nativeCandidateForTest})
      : _client = client, _nativeCandidateForTest = nativeCandidateForTest;

  static const String _feedUrl =
      'https://www.data.jma.go.jp/developer/xml/feed/eqvol.xml';
  static const Map<String, String> _headers = {
    'Referer': 'https://www.data.jma.go.jp/',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
  };

  final http.Client? _client;
  final bool? _nativeCandidateForTest;
  bool get _native => NativeJmaAshfall.supported &&
      (_nativeCandidateForTest ?? NativeJmaAshfall.selectedByBuild);

  Future<List<VolcanoAshfallWindow>> fetchFor(VolcanoEventData volcano) async {
    final native = _native;
    if (native) NativeJmaAshfall.requireAbi();
    if (volcano.isCanceled) return const [];
    final ashfall = volcano.isAshfallForecast;
    final hasCode = volcano.volcanoCode.trim().isNotEmpty;
    final hasTime = volcano.reportTime != null;
    final admitted = native
        ? NativeJmaAshfall.gate(0, (ashfall ? 1 : 0) | (hasCode ? 2 : 0) | (hasTime ? 4 : 0)) == 1
        : ashfall && hasCode && hasTime;
    if (!admitted) return const [];
    final deadline = native
        ? Duration(milliseconds: NativeJmaAshfall.gate(3, 0))
        : const Duration(seconds: 15);
    final client = _client ?? createSourceHttpClient();
    try {
      final response = await client
          .get(Uri.parse(_feedUrl), headers: _headers)
          .timeout(deadline);
      final feedOk = native ? NativeJmaAshfall.gate(1, response.statusCode) == 1 : response.statusCode == 200;
      if (!feedOk) return const [];

      final xml = utf8.decode(response.bodyBytes, allowMalformed: true);
      final entries = native
          ? [for (final (id, link, updated) in NativeJmaAshfall.feed(xml, volcano.kindCode))
              _FeedEntry(id: id, link: link, updated: updated)]
          : _parseFeedEntries(xml).where((entry) => entry.id.contains(volcano.kindCode)).toList();
      if (entries.isEmpty) return const [];

      final offsetHours = native ? NativeJmaAshfall.gate(4, 0) : 9;
      final expectedUtc = _toUtcInstant(volcano.reportTime!, offsetHours);
      entries.sort((left, right) {
        final leftDelta = native
            ? NativeJmaAshfall.gap(left.updated, expectedUtc)
            : _utcDifference(left.updated, expectedUtc);
        final rightDelta = native
            ? NativeJmaAshfall.gap(right.updated, expectedUtc)
            : _utcDifference(right.updated, expectedUtc);
        return leftDelta.compareTo(rightDelta);
      });

      // Feed updated time only ranks candidates. Every detail document must
      // pass shared metadata validation (EventID, product kind, InfoType,
      // ReportDateTime/TargetDateTime, and Serial) before returning polygons.
      for (final entry in entries.take(native ? NativeJmaAshfall.gate(2, 0) : 18)) {
        final url = entry.link;
        if (url == null) continue;
        final detailResponse = await client
            .get(url, headers: _headers)
            .timeout(deadline);
        final detailOk = native
            ? NativeJmaAshfall.gate(1, detailResponse.statusCode) == 1
            : detailResponse.statusCode == 200;
        if (!detailOk) continue;
        final xml = utf8.decode(detailResponse.bodyBytes, allowMalformed: true);
        if (!_matchesDetailMetadata(xml, volcano, expectedUtc, offsetHours)) {
          continue;
        }
        if (native) {
          final windows = NativeJmaAshfall.detail(xml, expectedEvent: volcano.volcanoCode);
          if (windows.isNotEmpty) return windows;
          continue;
        }
        final detail = _parseDetail(xml);
        if (detail == null ||
            detail.eventId != volcano.volcanoCode.trim() ||
            detail.windows.isEmpty) {
          continue;
        }
        return detail.windows;
      }
      return const [];
    } catch (_) {
      return const [];
    } finally {
      if (_client == null) client.close();
    }
  }

  @visibleForTesting
  List<VolcanoAshfallWindow> parseDetailForTesting(String xml) {
    if (_native) {
      NativeJmaAshfall.requireAbi();
      return NativeJmaAshfall.detail(xml);
    }
    return _parseDetail(xml)?.windows ?? const [];
  }

  static int _utcDifference(DateTime? time, DateTime expected) {
    if (time == null) return 1 << 30;
    return time.toUtc().difference(expected).inSeconds.abs();
  }

  static DateTime _toUtcInstant(DateTime value, int defaultOffsetHours) {
    if (value.isUtc) return value;
    return _sourceClockToUtc(value, defaultOffsetHours);
  }

  static DateTime _sourceClockToUtc(DateTime sourceClock, int offsetHours) {
    return DateTime.utc(
      sourceClock.year,
      sourceClock.month,
      sourceClock.day,
      sourceClock.hour,
      sourceClock.minute,
      sourceClock.second,
      sourceClock.millisecond,
      sourceClock.microsecond,
    ).subtract(Duration(hours: offsetHours));
  }

  bool _matchesDetailMetadata(
    String xml,
    VolcanoEventData volcano,
    DateTime expectedReportUtc,
    int offsetHours,
  ) {
    final head = _section(xml, 'Head');
    if (head == null) return false;

    final detailEventId = _tag(head, 'EventID').trim();
    if (detailEventId.isEmpty || detailEventId != volcano.volcanoCode.trim()) {
      return false;
    }

    final detailInfoType = _decode(_tag(head, 'InfoType')).trim();
    if (detailInfoType == '取消') return false;

    final expectedKind = volcano.kindCode.trim().toUpperCase();
    final control = _section(xml, 'Control') ?? '';
    final detailKind = _detectAshfallKindCode(control, head);
    if (detailKind != null && detailKind != expectedKind) {
      return false;
    }

    final detailReportRaw = _date(_tag(head, 'ReportDateTime'));
    if (detailReportRaw == null) return false;
    final detailReportUtc = _toUtcInstant(detailReportRaw, offsetHours);

    final detailTargetRaw = _date(_tag(head, 'TargetDateTime'));
    final detailTargetUtc = detailTargetRaw == null
        ? null
        : _toUtcInstant(detailTargetRaw, offsetHours);
    final expectedTargetUtc = volcano.targetTime == null
        ? null
        : _toUtcInstant(volcano.targetTime!, offsetHours);

    if (expectedTargetUtc != null &&
        detailTargetUtc != null &&
        detailTargetUtc.difference(expectedTargetUtc).inSeconds != 0) {
      return false;
    }

    final exactReportMatch =
        detailReportUtc.difference(expectedReportUtc).inSeconds == 0;
    final samePeriodCorrection =
        detailInfoType == '訂正' &&
        expectedTargetUtc != null &&
        detailTargetUtc != null &&
        detailTargetUtc.difference(expectedTargetUtc).inSeconds == 0 &&
        detailReportUtc.isAfter(expectedReportUtc);

    if (!exactReportMatch && !samePeriodCorrection) {
      return false;
    }

    final serialText = _tag(head, 'Serial').trim();
    final detailSerial = serialText.isEmpty ? null : int.tryParse(serialText);
    if (volcano.updates > 0 && detailSerial != null) {
      if (samePeriodCorrection) {
        if (detailSerial < volcano.updates) return false;
      } else if (detailSerial != volcano.updates) {
        return false;
      }
    }

    return true;
  }

  String? _detectAshfallKindCode(String control, String head) {
    final explicit = [
      _tag(control, 'KindCode'),
      _tag(head, 'KindCode'),
      _tag(head, 'InfoKindCode'),
    ].map((s) => s.trim().toUpperCase()).firstWhere((s) => s.isNotEmpty, orElse: () => '');
    if (explicit.isNotEmpty) return explicit;

    final descriptors = [
      _decode(_tag(control, 'Title')),
      _decode(_tag(head, 'Title')),
      _decode(_tag(head, 'InfoKind')),
    ].join(' ');
    final codeMatch = RegExp(r'\bVFVO\d{2}\b').firstMatch(descriptors);
    if (codeMatch != null) return codeMatch.group(0);
    if (descriptors.contains('噴火速報')) return 'VFVO56';
    if (descriptors.contains('噴火警報')) return 'VFVO50';
    if (descriptors.contains('解説情報')) return 'VFVO51';
    if (descriptors.contains('速報')) return 'VFVO53';
    if (descriptors.contains('詳細')) return 'VFVO54';
    if (descriptors.contains('定時')) return 'VFVO55';
    return null;
  }

  List<_FeedEntry> _parseFeedEntries(String xml) {
    final entries = <_FeedEntry>[];
    final entryPattern = RegExp(r'<entry>(.*?)</entry>', dotAll: true);
    for (final match in entryPattern.allMatches(xml)) {
      final block = match.group(1) ?? '';
      final id = _tag(block, 'id').trim();
      final href = RegExp(
        r'<link[^>]*href="([^"]+)"[^>]*/?>',
      ).firstMatch(block)?.group(1)?.trim();
      if (id.isEmpty || href == null || href.isEmpty) continue;
      entries.add(
        _FeedEntry(
          id: id,
          link: Uri.tryParse(href),
          updated: _date(_tag(block, 'updated')),
        ),
      );
    }
    return entries;
  }

  _AshfallDetail? _parseDetail(String xml) {
    final head = _section(xml, 'Head');
    final body = _section(xml, 'Body');
    if (head == null || body == null) return null;
    final eventId = _tag(head, 'EventID').trim();
    if (eventId.isEmpty) return null;

    final windows = <VolcanoAshfallWindow>[];
    final ashInfoPattern = RegExp(
      r'<AshInfo\b([^>]*)>(.*?)</AshInfo>',
      dotAll: true,
    );
    for (final match in ashInfoPattern.allMatches(body)) {
      final attributes = match.group(1) ?? '';
      final block = match.group(2) ?? '';
      final label =
          RegExp(r'type="([^"]+)"').firstMatch(attributes)?.group(1)?.trim() ??
          '';
      final items = <VolcanoAshfallItem>[];
      for (final itemMatch in RegExp(
        r'<Item\b[^>]*>(.*?)</Item>',
        dotAll: true,
      ).allMatches(block)) {
        final item = _parseItem(itemMatch.group(1) ?? '');
        if (item != null) items.add(item);
      }
      if (items.isEmpty) continue;
      windows.add(
        VolcanoAshfallWindow(
          label: _decode(label),
          startTime: _date(_tag(block, 'StartTime')),
          endTime: _date(_tag(block, 'EndTime')),
          items: List.unmodifiable(items),
        ),
      );
    }
    return _AshfallDetail(
      eventId: eventId,
      windows: List.unmodifiable(windows),
    );
  }

  VolcanoAshfallItem? _parseItem(String xml) {
    final kind = _section(xml, 'Kind');
    final property = _section(kind ?? '', 'Property');
    final phenomenon = _decode(_tag(kind ?? '', 'Name')).trim();
    if (phenomenon.isEmpty) return null;

    final areaNames = <String>[];
    final areaCodes = <String>[];
    final seenAreas = <String>{};
    for (final areaBlock in RegExp(
      r'<Area\b[^>]*>(.*?)</Area>',
      dotAll: true,
    ).allMatches(xml)) {
      final areaXml = areaBlock.group(1) ?? '';
      final name = _decode(_tag(areaXml, 'Name')).trim();
      final code = _tag(areaXml, 'Code').trim();
      if (name.isEmpty || !seenAreas.add('$name|$code')) continue;
      areaNames.add(name);
      areaCodes.add(code);
    }

    final polygons = <List<VolcanoAshfallCoordinate>>[];
    final polygonPattern = RegExp(
      r'<(?:[A-Za-z0-9_]+:)?Polygon\b[^>]*>(.*?)</(?:[A-Za-z0-9_]+:)?Polygon>',
      dotAll: true,
    );
    for (final polygonMatch in polygonPattern.allMatches(property ?? '')) {
      final points = _parsePolygon(_decode(polygonMatch.group(1) ?? ''));
      if (points.length >= 3) polygons.add(List.unmodifiable(points));
    }

    return VolcanoAshfallItem(
      phenomenon: phenomenon,
      phenomenonCode: _tag(kind ?? '', 'Code').trim(),
      areaNames: List.unmodifiable(areaNames),
      areaCodes: List.unmodifiable(areaCodes),
      plumeDirection: _decode(
        _tagWithOptionalPrefix(property ?? '', 'PlumeDirection'),
      ).trim(),
      distanceKm: _finiteDouble(_tag(property ?? '', 'Distance')),
      sizeCm: _finiteDouble(_tag(property ?? '', 'Size')),
      polygons: List.unmodifiable(polygons),
    );
  }

  List<VolcanoAshfallCoordinate> _parsePolygon(String raw) {
    final points = <VolcanoAshfallCoordinate>[];
    final coordinatePattern = RegExp(
      r'([+-]\d{1,2}(?:\.\d+)?)([+-]\d{2,3}(?:\.\d+)?)',
    );
    for (final match in coordinatePattern.allMatches(raw)) {
      final latitude = double.tryParse(match.group(1) ?? '');
      final longitude = double.tryParse(match.group(2) ?? '');
      if (latitude == null ||
          longitude == null ||
          !latitude.isFinite ||
          !longitude.isFinite) {
        continue;
      }
      points.add(
        VolcanoAshfallCoordinate(latitude: latitude, longitude: longitude),
      );
    }
    return points;
  }

  String? _section(String xml, String tag) {
    return RegExp(
      '<$tag(?:\\s[^>]*)?>(.*?)</$tag>',
      dotAll: true,
    ).firstMatch(xml)?.group(1);
  }

  String _tag(String xml, String tag) {
    return _section(xml, tag) ?? '';
  }

  String _tagWithOptionalPrefix(String xml, String tag) {
    return RegExp(
          '<(?:[A-Za-z0-9_]+:)?$tag(?:\\s[^>]*)?>(.*?)</(?:[A-Za-z0-9_]+:)?$tag>',
          dotAll: true,
        ).firstMatch(xml)?.group(1) ??
        '';
  }

  DateTime? _date(String value) {
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : DateTime.tryParse(trimmed);
  }

  double? _finiteDouble(String value) {
    final result = double.tryParse(value.trim());
    return result != null && result.isFinite ? result : null;
  }

  String _decode(String value) {
    return value
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'");
  }
}

class _FeedEntry {
  final String id;
  final Uri? link;
  final DateTime? updated;

  const _FeedEntry({
    required this.id,
    required this.link,
    required this.updated,
  });
}

class _AshfallDetail {
  final String eventId;
  final List<VolcanoAshfallWindow> windows;

  const _AshfallDetail({required this.eventId, required this.windows});
}
