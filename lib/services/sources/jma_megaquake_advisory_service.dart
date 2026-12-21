import 'source_http_client.dart';
import 'native_jma_megaquake_lifecycle.dart'
    if (dart.library.io) 'native_jma_megaquake_lifecycle_io.dart'
    if (dart.library.js_interop) 'native_jma_megaquake_lifecycle_web.dart';
import 'native_jma_megaquake_http.dart'
    if (dart.library.io) 'native_jma_megaquake_http_io.dart'
    if (dart.library.js_interop) 'native_jma_megaquake_http_web.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../models/jma_megaquake_advisory.dart';
import '../live_display_time.dart';

/// Polls the JMA eqvol Atom feed for Nankai Trough and
/// Hokkaido/Sanriku subsequent-earthquake advisories.
///
/// Kept as a sidebar bulletin, not a map layer:
/// - VYSE50 南海トラフ地震臨時情報
/// - VYSE51 南海トラフ地震関連解説情報（定例外）
/// - VYSE52 南海トラフ地震関連解説情報（定例）
/// - VYSE60 北海道・三陸沖後発地震注意情報
class JmaMegaquakeAdvisoryService {
  JmaMegaquakeAdvisoryService({http.Client? client, DateTime Function()? now, this.nativeLifecycleForTest, this.nativeHttpForTest})
    : _client = client ?? createSourceHttpClient(),
      _ownsClient = client == null,
      _now = now ?? DateTime.now;

  static const String feedUrl =
      'https://www.data.jma.go.jp/developer/xml/feed/eqvol.xml';
  static const Duration refreshInterval = Duration(minutes: 10);
  static const Map<String, String> _headers = {
    'Referer': 'https://www.data.jma.go.jp/',
    'User-Agent':
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
  };

  final http.Client _client;
  final bool _ownsClient;
  final DateTime Function() _now;
  final bool? nativeLifecycleForTest;
  final bool? nativeHttpForTest;
  bool get _nativeHttp => NativeJmaMegaquakeHttp.supported &&
      (nativeHttpForTest ?? NativeJmaMegaquakeHttp.selected);
  bool get _nativeLifecycle => NativeJmaMegaquakeLifecycle.supported &&
      (nativeLifecycleForTest ??
          (_nativeHttp || NativeJmaMegaquakeLifecycle.selectedByBuild));
  String? _nativeLifecycleError;
  String? get nativeLifecycleError => _nativeLifecycleError;

  bool _lifecycleReady() {
    if (!_nativeLifecycle && !_nativeHttp) return true;
    try {
      if (_nativeLifecycle) NativeJmaMegaquakeLifecycle.requireAbi();
      if (_nativeHttp) NativeJmaMegaquakeHttp.requireAbi();
      _nativeLifecycleError = null;
      return true;
    } on StateError catch (e) {
      _nativeLifecycleError = e.message;
      debugPrint(_nativeLifecycleError);
      return false;
    }
  }
  int _keywordWire(JmaMegaquakeKeyword keyword) => switch(keyword) {
    JmaMegaquakeKeyword.investigating => 0,
    JmaMegaquakeKeyword.megaquakeWarning => 1,
    JmaMegaquakeKeyword.megaquakeAdvisory => 2,
    JmaMegaquakeKeyword.investigationEnded => 3,
    JmaMegaquakeKeyword.extraCommentary => 4,
    JmaMegaquakeKeyword.routineCommentary => 5,
    JmaMegaquakeKeyword.subsequentQuakeWatch => 6,
    JmaMegaquakeKeyword.unknown => 7,
  };
  int _priority(JmaMegaquakeKeyword keyword) => _nativeLifecycle
      ? NativeJmaMegaquakeLifecycle.rule(3,_keywordWire(keyword))
      : jmaMegaquakePriority(keyword);
  bool _mergeCommentary(JmaMegaquakeAdvisory incoming,JmaMegaquakeAdvisory existing) {
    if (_nativeLifecycle) {
      return NativeJmaMegaquakeLifecycle.rule(2,
        incoming.family == JmaMegaquakeFamily.nankai ? 1 : 0,
        incoming.telegramCode == 'VYSE51' ? 1 : 0,
        _keywordWire(existing.keyword)) == 1;
    }
    return incoming.family == JmaMegaquakeFamily.nankai &&
        incoming.telegramCode == 'VYSE51' &&
        (existing.keyword == JmaMegaquakeKeyword.megaquakeWarning ||
            existing.keyword == JmaMegaquakeKeyword.megaquakeAdvisory ||
            existing.keyword == JmaMegaquakeKeyword.investigating);
  }
  final ValueNotifier<List<JmaMegaquakeAdvisory>> activeNotifier =
      ValueNotifier<List<JmaMegaquakeAdvisory>>(const []);
  final Map<JmaMegaquakeFamily, JmaMegaquakeAdvisory> _byFamily = {};
  final Set<String> _seenIds = {};

  Timer? _timer;
  Timer? _expireTimer;
  bool _started = false;
  bool _fetching = false;

  List<JmaMegaquakeAdvisory> get active => activeNotifier.value;

  void recheckExpiry() {
    if (!_lifecycleReady()) return;
    if (!_expireIfNeeded()) _scheduleExpiry();
  }

  void start({Duration interval = refreshInterval}) {
    if (!_lifecycleReady()) return;
    if (_started) {
      if (active.isEmpty) unawaited(fetchNow());
      return;
    }
    _started = true;
    _timer?.cancel();
    _timer = Timer.periodic(interval, (_) => unawaited(fetchNow()));
    unawaited(fetchNow());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _expireTimer?.cancel();
    _expireTimer = null;
    _started = false;
  }

  void dispose() {
    stop();
    activeNotifier.dispose();
    if (_ownsClient) _client.close();
  }

  Future<void> fetchNow() async {
    if (!_lifecycleReady()) return;
    if (_fetching) return;
    _fetching = true;
    try {
      final response = await _client
          .get(Uri.parse(feedUrl), headers: _headers)
          .timeout(_httpTimeout());
      if (!_httpAccepted(response.statusCode)) {
        debugPrint('JMA megaquake feed HTTP ${response.statusCode}');
        _expireIfNeeded();
        return;
      }

      final xml = utf8.decode(response.bodyBytes, allowMalformed: true);
      final entries = _nativeHttp
          ? _nativeFeed(xml, sort: true)
          : _parseFeedEntries(xml).where(_isTargetEntry).toList();
      if (!_nativeHttp) entries.sort((left, right) {
        final leftTime = left.updated ?? DateTime.fromMillisecondsSinceEpoch(0);
        final rightTime =
            right.updated ?? DateTime.fromMillisecondsSinceEpoch(0);
        return rightTime.compareTo(leftTime);
      });

      final cap = _nativeLifecycle ? NativeJmaMegaquakeLifecycle.rule(5,0) : 12;
      for (final entry in entries.take(cap)) {
        if (_seenIds.contains(entry.id)) continue;
        final advisory = await _fetchDetail(entry);
        _seenIds.add(entry.id);
        if (_nativeLifecycle
            ? NativeJmaMegaquakeLifecycle.rule(4,_seenIds.length) == 1
            : _seenIds.length > 200) {
          _seenIds.remove(_seenIds.first);
        }
        if (advisory == null) continue;
        _ingest(advisory);
      }
      _expireIfNeeded();
    } catch (error) {
      debugPrint('JMA megaquake fetch error: $error');
    } finally {
      _fetching = false;
    }
  }

  @visibleForTesting
  JmaMegaquakeAdvisory? parseDetailForTesting(
    String xml, {
    String id = '',
    String detailUrl = '',
    String telegramHint = '',
  }) {
    if (_nativeHttp) {
      NativeJmaMegaquakeHttp.requireAbi();
      return _nativeDetail(xml, id, detailUrl, telegramHint);
    }
    return _parseDetailXml(
      xml,
      id: id,
      detailUrl: detailUrl,
      telegramHint: telegramHint,
    );
  }

  @visibleForTesting
  List<String> targetEntryIdsForTesting(String xml) {
    if (_nativeHttp) {
      NativeJmaMegaquakeHttp.requireAbi();
      return _nativeFeed(xml, sort: false).map((entry) => entry.id).toList();
    }
    return _parseFeedEntries(
      xml,
    ).where(_isTargetEntry).map((entry) => entry.id).toList();
  }

  @visibleForTesting
  void ingestForTesting(JmaMegaquakeAdvisory advisory) {
    if (!_lifecycleReady()) return;
    _ingest(advisory);
    _expireIfNeeded();
  }

  /// 接收 Android 前台服务已经完成请求和过期判断的结果。
  void ingestExternal(List<JmaMegaquakeAdvisory> advisories) {
    if (!_lifecycleReady()) return;
    _byFamily.clear();
    for (final advisory in advisories) {
      if (_isActive(advisory)) _byFamily[advisory.family] = advisory;
    }
    activeNotifier.value = _sortedActive();
    _scheduleExpiry();
  }

  /// Ingests the snapshot returned by Wolfx Open API
  /// `jma_special_eq.json` or its WebSocket equivalent.
  ///
  /// The service keeps the same family, priority and expiry rules as the
  /// existing JMA feed. The input map is copied and never rewritten.
  void ingestWolfxSnapshot(Map<String, dynamic> snapshot) {
    final rawReports = snapshot['reports'];
    if (rawReports is! List) return;
    final appendices = snapshot['appendices'] is List
        ? (snapshot['appendices'] as List)
              .map((item) => item?.toString() ?? '')
              .toList(growable: false)
        : const <String>[];
    final parsed = <JmaMegaquakeAdvisory>[];
    for (final raw in rawReports) {
      if (raw is! Map) continue;
      final report = Map<String, dynamic>.from(raw);
      final code = report['product']?.toString().trim() ?? '';
      final serialCode = report['code']?.toString().trim() ?? '';
      final serialName =
          report['label']?.toString().trim() ??
          report['kind']?.toString().trim() ??
          '';
      final headTitle = report['title']?.toString().trim() ?? '';
      final telegramCode = code;
      final keyword = jmaMegaquakeKeywordFrom(
        serialCode: serialCode,
        serialName: serialName,
        headTitle: headTitle,
        telegramCode: telegramCode,
      );
      final reportTime = DateTime.tryParse(
        report['time']?.toString() ?? report['issuedAt']?.toString() ?? '',
      );
      final appendixIndex = report['appendix'];
      final appendix =
          appendixIndex is num &&
              appendixIndex.toInt() >= 0 &&
              appendixIndex.toInt() < appendices.length
          ? appendices[appendixIndex.toInt()]
          : '';
      final bodyText = report['text']?.toString().trim() ?? '';
      final notice = report['notice']?.toString().trim() ?? '';
      final next = report['next']?.toString().trim() ?? '';
      final eventIds = report['eventIds'] is List
          ? (report['eventIds'] as List)
                .map((item) => item?.toString().trim() ?? '')
                .where((item) => item.isNotEmpty)
                .toList(growable: false)
          : const <String>[];
      if (telegramCode.isEmpty && headTitle.isEmpty && serialName.isEmpty) {
        continue;
      }
      final isCancelled = report['status']?.toString().trim() == 'cancelled';
      parsed.add(
        JmaMegaquakeAdvisory(
          id: report['id']?.toString().trim() ?? '',
          eventId: eventIds.isNotEmpty ? eventIds.first : '',
          family: telegramCode == 'VYSE60'
              ? JmaMegaquakeFamily.hokkaidoSanriku
              : JmaMegaquakeFamily.nankai,
          telegramCode: telegramCode,
          keyword: keyword,
          title: headTitle.isNotEmpty ? headTitle : serialName,
          headTitle: headTitle,
          infoType: isCancelled ? '取消' : '',
          serialName: serialName,
          serialCode: serialCode,
          headline: report['title']?.toString().trim() ?? '',
          bodyText: [
            bodyText,
            notice,
            appendix,
          ].where((item) => item.isNotEmpty).join('\n\n'),
          nextAdvisory: next,
          reportTime: reportTime,
          expiresAt: reportTime?.add(jmaMegaquakeTtl(keyword)),
        ),
      );
    }
    ingestExternal(parsed);
  }

  Future<JmaMegaquakeAdvisory?> _fetchDetail(_FeedEntry entry) async {
    final url = entry.link;
    if (url == null) return null;
    try {
      final response = await _client
          .get(url, headers: _headers)
          .timeout(_httpTimeout());
      if (!_httpAccepted(response.statusCode)) return null;
      final xml = utf8.decode(response.bodyBytes, allowMalformed: true);
      if (_nativeHttp) {
        return _nativeDetail(xml, entry.id, url.toString(), entry.title,
            fromFeed: true);
      }
      return _parseDetailXml(
        xml, id: entry.id, detailUrl: url.toString(),
        telegramHint: _telegramCodeFrom(entry.id, url.toString(), entry.title),
      );
    } catch (_) {
      return null;
    }
  }

  Duration _httpTimeout() {
    if (!_nativeHttp) return const Duration(seconds: 15);
    final result = NativeJmaMegaquakeHttp.command('http', const {}) as Map;
    return Duration(seconds: result['timeoutSeconds'] as int);
  }

  bool _httpAccepted(int status) {
    if (!_nativeHttp) return status == 200;
    return (NativeJmaMegaquakeHttp.command('http', {'status':status}) as Map)
        ['admitted'] as bool;
  }

  List<_FeedEntry> _nativeFeed(String xml, {required bool sort}) {
    final wire = NativeJmaMegaquakeHttp.command('feed', {'xml':xml}) as List;
    final rows = [
      for (final row in wire.cast<Map<String,dynamic>>())
        _FeedEntry(
          id:row['id'] as String,
          link:Uri.tryParse(row['href'] as String),
          title:row['title'] as String,
          updated:_date(row['updated'] as String),
          content:row['content'] as String,
        ),
    ];
    final order = NativeJmaMegaquakeHttp.command('feedOrder', {
      'sort':sort,
      'rows': [
        for (final row in rows)
          {
            'id':row.id,'url':row.link.toString(),'title':row.title,
            'content':row.content,'micros':row.updated?.microsecondsSinceEpoch,
          },
      ],
    }) as List;
    return [for(final i in order.cast<int>()) rows[i]];
  }

  JmaMegaquakeAdvisory? _nativeDetail(String xml, String id, String url,
      String hint, {bool fromFeed = false}) {
    final raw = NativeJmaMegaquakeHttp.command('detail', {
      'xml':xml,'id':id,'detailUrl':url,'hint':hint,'fromFeed':fromFeed,
    }) as Map?;
    if (raw == null) return null;
    // DateTime.tryParse and local wall time are host transport normalization.
    // Classification, duration kind and all product fields came from Rust.
    final report = _date(raw['reportDate'] as String);
    final ttl = liveDisplayLifetime(LiveDisplayLifetime.values[raw['ttlKind'] as int]);
    return JmaMegaquakeAdvisory.fromMap({
      ...raw,
      'reportTime':report?.toIso8601String(),
      'expiresAt':report?.add(ttl).toIso8601String(),
    });
  }

  JmaMegaquakeAdvisory? _parseDetailXml(
    String xml, {
    required String id,
    required String detailUrl,
    required String telegramHint,
  }) {
    final control = _section(xml, 'Control');
    final head = _section(xml, 'Head');
    if (head == null) return null;

    final status = _decode(_tag(control ?? '', 'Status'));
    if (status.contains('訓練') ||
        status.contains('试验') ||
        status.contains('試験')) {
      return null;
    }

    final title = _decode(_tag(control ?? '', 'Title'));
    final headTitle = _decode(_tag(head, 'Title'));
    final telegramCode = _telegramCodeFrom(
      id,
      detailUrl,
      '$title $headTitle $telegramHint',
    );
    if (telegramCode.isEmpty &&
        !_looksLikeMegaquakeTitle('$title $headTitle')) {
      return null;
    }

    final eventId = _tag(head, 'EventID').trim();
    if (eventId.isEmpty) return null;

    final infoType = _decode(_tag(head, 'InfoType'));
    final serial = _decode(_tag(head, 'Serial'));
    final headline = _decode(_tag(_section(head, 'Headline') ?? '', 'Text'));
    final reportTime = _date(_tag(head, 'ReportDateTime'));

    final body = _section(xml, 'Body');
    final earthquakeInfo = _section(body ?? '', 'EarthquakeInfo');
    final infoSerial = _section(earthquakeInfo ?? '', 'InfoSerial');
    final serialName = _decode(_tag(infoSerial ?? '', 'Name'));
    final serialCode = _tag(infoSerial ?? '', 'Code').trim();

    var resolvedCode = telegramCode.isNotEmpty
        ? telegramCode
        : _telegramCodeFromTitle('$title $headTitle');
    if (serialCode == '200') {
      resolvedCode = 'VYSE52';
    } else if ((serialCode == '210' || serialCode == '219') &&
        (resolvedCode.isEmpty || resolvedCode == 'VYSE52')) {
      resolvedCode = 'VYSE51';
    }

    final family = resolvedCode == 'VYSE60'
        ? JmaMegaquakeFamily.hokkaidoSanriku
        : JmaMegaquakeFamily.nankai;
    final keyword = jmaMegaquakeKeywordFrom(
      serialCode: serialCode,
      serialName: serialName,
      headTitle: headTitle,
      telegramCode: resolvedCode,
    );

    final bodyText = _firstNonEmpty([
      _decode(_tag(earthquakeInfo ?? '', 'Text')),
      _decode(_tag(body ?? '', 'Text')),
      headline,
    ]);
    final nextAdvisory = _decode(_tag(body ?? '', 'NextAdvisory'));
    final expiresAt = reportTime?.add(jmaMegaquakeTtl(keyword));

    return JmaMegaquakeAdvisory(
      id: id.isNotEmpty ? id : '$resolvedCode|$eventId|$serialCode',
      eventId: eventId,
      family: family,
      telegramCode: resolvedCode,
      keyword: keyword,
      title: title.isNotEmpty ? title : headTitle,
      headTitle: headTitle,
      infoType: infoType,
      serial: serial,
      serialName: serialName,
      serialCode: serialCode,
      headline: headline,
      bodyText: bodyText,
      nextAdvisory: nextAdvisory,
      reportTime: reportTime,
      expiresAt: expiresAt,
      detailUrl: detailUrl,
    );
  }

  void _ingest(JmaMegaquakeAdvisory advisory) {
    if (advisory.isCanceled) {
      final existing = _byFamily[advisory.family];
      // 取消报只清除同一事件族中的同一 EventID，且不能倒退覆盖新报。
      if (existing != null &&
          existing.eventId == advisory.eventId &&
          _reportTimeIsCurrent(advisory, existing)) {
        _byFamily.remove(advisory.family);
      }
      _publish();
      return;
    }
    if (!_isActive(advisory)) return;

    final existing = _byFamily[advisory.family];
    if (existing != null &&
        _isActive(existing) &&
        _mergeCommentary(advisory,existing)) {
      _byFamily[advisory.family] = existing.copyWith(
        id: advisory.id,
        telegramCode: advisory.telegramCode,
        title: advisory.title,
        headTitle: advisory.headTitle,
        infoType: advisory.infoType,
        serial: advisory.serial,
        serialName: advisory.serialName.isNotEmpty
            ? advisory.serialName
            : existing.serialName,
        serialCode: advisory.serialCode.isNotEmpty
            ? advisory.serialCode
            : existing.serialCode,
        headline: advisory.headline.isNotEmpty
            ? advisory.headline
            : existing.headline,
        bodyText: advisory.bodyText.isNotEmpty
            ? advisory.bodyText
            : existing.bodyText,
        nextAdvisory: advisory.nextAdvisory.isNotEmpty
            ? advisory.nextAdvisory
            : existing.nextAdvisory,
        reportTime: advisory.reportTime ?? existing.reportTime,
        detailUrl: advisory.detailUrl.isNotEmpty
            ? advisory.detailUrl
            : existing.detailUrl,
      );
      _publish();
      return;
    }
    if (existing != null &&
        _isActive(existing) &&
        _priority(advisory.keyword) <
            _priority(existing.keyword)) {
      return;
    }

    _byFamily[advisory.family] = advisory;
    _publish();
  }

  bool _expireIfNeeded() {
    final stale = _byFamily.entries
        .where((entry) => !_isActive(entry.value))
        .map((entry) => entry.key)
        .toList();
    if (stale.isEmpty && _sortedActive().length == active.length) {
      return false;
    }
    for (final family in stale) {
      _byFamily.remove(family);
    }
    _publish();
    return true;
  }

  void _publish() {
    final next = _sortedActive();
    final current = active;
    if (current.length == next.length) {
      var same = true;
      for (var i = 0; i < next.length; i++) {
        if (current[i].signature != next[i].signature) {
          same = false;
          break;
        }
      }
      if (same) {
        _scheduleExpiry();
        return;
      }
    }
    activeNotifier.value = next;
    for (final advisory in next) {
      debugPrint(
        'JMA megaquake ${advisory.telegramCode} '
        '${advisory.keywordLabel} ${advisory.eventId}',
      );
    }
    _scheduleExpiry();
  }

  void _scheduleExpiry() {
    _expireTimer?.cancel();
    _expireTimer = null;
    DateTime? soonest;
    for (final advisory in _byFamily.values) {
      final expiresAt = advisory.expiresAt;
      if (expiresAt == null) continue;
      if (soonest == null || (_nativeLifecycle
          ? NativeJmaMegaquakeLifecycle.rule(7,soonest.microsecondsSinceEpoch,expiresAt.microsecondsSinceEpoch)==1
          : expiresAt.isBefore(soonest))) {
        soonest = expiresAt;
      }
    }
    if (soonest == null) return;
    final delay = _nativeLifecycle
        ? Duration(microseconds:NativeJmaMegaquakeLifecycle.rule(6,_now().microsecondsSinceEpoch,soonest.microsecondsSinceEpoch))
        : soonest.toUtc().difference(_now().toUtc());
    if (delay <= Duration.zero) {
      _expireIfNeeded();
      return;
    }
    _expireTimer = Timer(delay, _expireIfNeeded);
  }

  List<JmaMegaquakeAdvisory> _sortedActive() {
    final items = _byFamily.values.where(_isActive).toList()
      ..sort((left, right) {
        final priority = _priority(
          right.keyword,
        ).compareTo(_priority(left.keyword));
        if (priority != 0) return priority;
        final leftTime =
            left.reportTime ?? DateTime.fromMillisecondsSinceEpoch(0);
        final rightTime =
            right.reportTime ?? DateTime.fromMillisecondsSinceEpoch(0);
        return rightTime.compareTo(leftTime);
      });
    return List<JmaMegaquakeAdvisory>.unmodifiable(items);
  }

  bool _isActive(JmaMegaquakeAdvisory advisory) {
    final now = _now();
    if (!_nativeLifecycle) return advisory.isActive(now:now);
    final expiry = advisory.expiresAt;
    return NativeJmaMegaquakeLifecycle.rule(0,(advisory.isCanceled?1:0)|(expiry==null?0:2),
      expiry?.microsecondsSinceEpoch??0,now.microsecondsSinceEpoch)==1;
  }

  bool _reportTimeIsCurrent(
    JmaMegaquakeAdvisory incoming,
    JmaMegaquakeAdvisory existing,
  ) {
    final incomingTime = incoming.reportTime;
    final existingTime = existing.reportTime;
    if (_nativeLifecycle) {
      return NativeJmaMegaquakeLifecycle.rule(1,incomingTime==null||existingTime==null?0:1,
        incomingTime?.microsecondsSinceEpoch??0,existingTime?.microsecondsSinceEpoch??0)==1;
    }
    if (incomingTime == null || existingTime == null) return true;
    return !incomingTime.toUtc().isBefore(existingTime.toUtc());
  }

  List<_FeedEntry> _parseFeedEntries(String xml) {
    final entries = <_FeedEntry>[];
    for (final match in RegExp(
      r'<entry>(.*?)</entry>',
      dotAll: true,
    ).allMatches(xml)) {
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
          title: _decode(_tag(block, 'title')),
          updated: _date(_tag(block, 'updated')),
          content: _decode(_tag(block, 'content')),
        ),
      );
    }
    return entries;
  }

  bool _isTargetEntry(_FeedEntry entry) {
    final haystack = '${entry.id} ${entry.link} ${entry.title} ${entry.content}'
        .toUpperCase();
    if (haystack.contains('VYSE50') ||
        haystack.contains('VYSE51') ||
        haystack.contains('VYSE52') ||
        haystack.contains('VYSE60')) {
      return true;
    }
    return _looksLikeMegaquakeTitle('${entry.title} ${entry.content}');
  }

  bool _looksLikeMegaquakeTitle(String text) {
    return text.contains('南海トラフ地震臨時情報') ||
        text.contains('南海トラフ地震関連解説情報') ||
        text.contains('北海道・三陸沖後発');
  }

  String _telegramCodeFrom(String id, String url, String title) {
    final haystack = '$id $url $title'.toUpperCase();
    for (final code in const ['VYSE50', 'VYSE51', 'VYSE52', 'VYSE60']) {
      if (haystack.contains(code)) return code;
    }
    return _telegramCodeFromTitle(title);
  }

  String _telegramCodeFromTitle(String title) {
    if (title.contains('北海道・三陸沖後発')) return 'VYSE60';
    if (title.contains('南海トラフ地震臨時情報')) return 'VYSE50';
    if (title.contains('南海トラフ地震関連解説情報')) return 'VYSE51';
    return '';
  }

  String _firstNonEmpty(List<String> values) {
    for (final value in values) {
      if (value.trim().isNotEmpty) return value.trim();
    }
    return '';
  }

  String? _section(String xml, String tag) {
    return RegExp(
      '<(?:[A-Za-z0-9_]+:)?$tag(?:\\s[^>]*)?>(.*?)</(?:[A-Za-z0-9_]+:)?$tag>',
      dotAll: true,
    ).firstMatch(xml)?.group(1);
  }

  String _tag(String xml, String tag) => _section(xml, tag) ?? '';

  DateTime? _date(String value) {
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : DateTime.tryParse(trimmed);
  }

  String _decode(String value) {
    return value
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .trim();
  }
}

class _FeedEntry {
  const _FeedEntry({
    required this.id,
    required this.link,
    required this.title,
    required this.updated,
    required this.content,
  });

  final String id;
  final Uri? link;
  final String title;
  final DateTime? updated;
  final String content;
}
