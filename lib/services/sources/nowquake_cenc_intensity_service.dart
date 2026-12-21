import 'hosted_aux_parse.dart';
import 'dart:async';
import 'api_json_decoder.dart';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:web_socket_channel/web_socket_channel.dart';
import 'source_socket.dart';

import '../../models/cenc_ir_data.dart';
import '../../models/source_status.dart';
import '../../models/unified_quake_data.dart';
import '../quake_event_adapter.dart';
import 'base_source.dart';
import 'native_nowquake_policy_stub.dart'
    if (dart.library.io) 'native_nowquake_policy_io.dart';

class NowQuakeCencIntensityService extends BaseSourceService {
  // Isolated Cut18: only a caller-owned zone can serve the authentic archived HTTP detail.
  static final cut18DetailReaderKey = Object();
  static const String preferenceKey =
      'api_source_nowquake_cenc_intensity_enabled';
  static const String _baseUrl = 'https://api-cencint-public.nowquake.cn';
  static const String _socketUrl =
      'wss://api-cencint-public.nowquake.cn/websocket';
  static const int _summaryCacheLimit = 20;
  static const int _detailCacheLimit = 16;
  static const Duration _detailCacheTtl = Duration(days: 1);

  int _policy(int op, int a, int b, int fallback) =>
      NativeNowquakePolicy.enabled ? NativeNowquakePolicy.apply(op, a, b) : fallback;

  bool _currentSerial(int serial) =>
      _policy(0, serial, _connectionSerial,
          serial == _connectionSerial ? 1 : 0) == 1;

  @override
  String get name => 'NowQuake';

  void Function(CencIrData data)? onCencIrData;
  void Function(List<Map<String, dynamic>> items)? onCencIrListUpdated;
  void Function()? onListAvailabilityChanged;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _socketSubscription;
  Timer? _reconnectTimer;
  Timer? _watchdogTimer;
  int _connectionSerial = 0;
  int _retrySeconds = 3;
  bool _manualClose = false;
  bool _receivedSocketPacket = false;
  DateTime _lastMessageAt = DateTime.fromMillisecondsSinceEpoch(0);
  final Map<String, Map<String, dynamic>> _summariesById = {};
  final Map<String, _NowQuakeDetailCacheEntry> _detailCache = {};
  DateTime? _lastListFetchAt;
  int? _listLoadingSerial;

  bool _listRequestCompleted = false;
  bool _listRequestSucceeded = false;

  bool get hasCompletedListRequest => _listRequestCompleted;
  bool get hasUsableList => _listRequestSucceeded && _summariesById.isNotEmpty;

  @override
  void connect() {
    if (_channel != null) return;
    NativeNowquakePolicy.requireAbi();
    _manualClose = false;
    _retrySeconds = 3;
    _reconnectTimer?.cancel();
    final serial = ++_connectionSerial;
    onStatusChanged?.call(SourceStatus.connecting);
    unawaited(_refreshListIfNeeded(serial));
    _openSocket(serial);
  }

  void _openSocket(int serial) {
    if (_manualClose || !_currentSerial(serial)) return;
    final channel = connectSourceSocket(
      Uri.parse(_socketUrl),
      connectTimeout: Duration(seconds: _policy(8, 0, 0, 10)),
    );
    _channel = channel;
    _receivedSocketPacket = false;
    _lastMessageAt = DateTime.now();

    _socketSubscription = channel.stream.listen(
      (raw) {
        if (!_isCurrent(channel, serial)) return;
        _lastMessageAt = DateTime.now();
        _markSocketHealthy(serial);
        if (HostedAuxParse.enabled) {
          unawaited(_enqueuePacket(raw));
        } else {
          _handleSocketMessage(raw);
        }
      },
      onError: (Object error) {
        if (!_isCurrent(channel, serial)) return;
        _log('WebSocket 错误: $error');
        _handleFailure(serial);
      },
      onDone: () {
        if (!_isCurrent(channel, serial)) return;
        _log('WebSocket 连接关闭');
        _handleFailure(serial);
      },
      cancelOnError: true,
    );

    unawaited(
      channel.ready
          .timeout(Duration(seconds: _policy(8, 0, 0, 10)))
          .then<void>((_) {
            if (!_isCurrent(channel, serial)) return;
            _log('WebSocket 已打开，等待服务器首包');
            _startWatchdog(serial);
          })
          .catchError((Object error) {
            if (!_isCurrent(channel, serial)) return;
            _log('WebSocket 握手失败: $error');
            _handleFailure(serial);
          }),
    );
  }

  bool _isCurrent(WebSocketChannel channel, int serial) {
    return !_manualClose &&
        _currentSerial(serial) &&
        identical(_channel, channel);
  }

  void _markSocketHealthy(int serial) {
    if (_receivedSocketPacket) return;
    _receivedSocketPacket = true;
    _retrySeconds = 3;
    onStatusChanged?.call(SourceStatus.connected);
    _log('WebSocket 首包已接收');
    unawaited(_refreshListIfNeeded(serial));
  }

  Future<void> _parseQueue = Future.value();
  int _ownerEpoch=0;
  Future<void> _enqueuePacket(dynamic raw) {
    // A packet admitted by _isCurrent belongs to the stream even when a
    // transport error immediately follows. Only explicit owner teardown
    // revokes pending work; subsequent connections share this ordering.
    final owner=_ownerEpoch;
    return _parseQueue = _parseQueue.then((_)async{
      if(_manualClose || owner!=_ownerEpoch)return;
      try{
        final parsed=await HostedAuxParse.run('nowquakePush',raw,_parsePacket);
        if(!_manualClose && owner==_ownerEpoch)_acceptPacket(parsed);
      }catch(error){ _log('WebSocket 数据解析失败: $error'); }
    });
  }
  @visibleForTesting
  Future<void> enqueuePacketForTest(dynamic raw)=>_enqueuePacket(raw);


  static (CencIrData, UnifiedQuakeData?, Map<String, dynamic>)? _parsePacket(
    dynamic raw,
  ) {
    final decoded = raw is List<int>
        ? decodeApiJsonBytes(raw)
        : decodeApiJson(raw.toString());
    if (decoded is! Map || decoded['type']?.toString() != 'data') return null;
    final data = HostedAuxParse.plain(decoded) as Map<String, dynamic>;
    final detail = CencIrData.fromNowQuakeJson(data);
    final admitted = NativeNowquakePolicy.enabled
        ? NativeNowquakePolicy.admitsPacket(detail.reportId.isNotEmpty, [
            for (final station in detail.instrumentIntensities) ...[
              station.latitude,
              station.longitude,
            ],
          ])
        : detail.reportId.isNotEmpty &&
            detail.instrumentIntensities.any((station) => station.hasUsableCoordinate);
    if (!admitted) {
      print('NowQuake: 忽略缺少事件ID或有效测站坐标的推送');
      return null;
    }
    return (detail, unifiedInfoFromJson(data), summaryFromJson(data));
  }

  void _acceptPacket(
    (CencIrData, UnifiedQuakeData?, Map<String, dynamic>)? parsed,
  ) {
    if (parsed == null) return;
    final (detail, infoEvent, summary) = parsed;
    _putDetail(
      detail.reportId,
      _NowQuakeDetailCacheEntry(detail, DateTime.now()),
    );
    onCencIrData?.call(detail);
    if (infoEvent != null) emitUnified(infoEvent);
    _putSummary(detail.reportId, summary);
    _listRequestSucceeded = true;
    _emitSummaryList();
    onListAvailabilityChanged?.call();
  }

  void _handleSocketMessage(dynamic raw) {
    try {
      _acceptPacket(_parsePacket(raw));
    } catch (error) {
      _log('WebSocket 数据解析失败: $error');
    }
  }

  static List<Map<String, dynamic>>? _parseList(List<int> bytes) {
    final decoded = decodeApiJsonBytes(bytes);
    if (decoded is! List) return null;
    return [
      for (final e in decoded)
        if (e is Map) summaryFromJson(Map<String, dynamic>.from(e)),
    ];
  }

  static CencIrData? _parseDetail(List<int> bytes) {
    final decoded = decodeApiJsonBytes(bytes);
    return decoded is Map
        ? CencIrData.fromNowQuakeJson(
            HostedAuxParse.plain(decoded) as Map<String, dynamic>,
          )
        : null;
  }

  @visibleForTesting
  Future<CencIrData?> parseDetailResponseForTest(List<int> raw) =>
      HostedAuxParse.run('nowquakeDetail', raw, _parseDetail);

  @visibleForTesting
  void handleSocketMessageForTest(dynamic raw) => _handleSocketMessage(raw);

  Future<void> _refreshListIfNeeded(int serial) async {
    if (_listLoadingSerial != null &&
        _policy(0, _listLoadingSerial!, serial,
            _listLoadingSerial == serial ? 1 : 0) == 1) return;
    final fetchedAt = _lastListFetchAt;
    final age = _summariesById.isNotEmpty && fetchedAt != null
        ? DateTime.now().difference(fetchedAt)
        : null;
    if (age != null &&
        _policy(1, age.inMicroseconds, 0,
          age < const Duration(seconds: 120) ? 1 : 0) == 1) {
      _completeListRequest(success: true);
      _emitSummaryList();
      return;
    }
    _listLoadingSerial = serial;
    try {
      final response = await http
          .get(Uri.parse('$_baseUrl/list?pageNo=0&pageSize=20'))
          .timeout(Duration(seconds: _policy(8, 1, 0, 15)));
      if (_manualClose || !_currentSerial(serial)) return;
      if (_policy(2, response.statusCode, 0, response.statusCode == 200 ? 1 : 0) == 0) {
        _completeListRequest(success: false);
        _log('首次列表请求失败: HTTP ${response.statusCode}');
        return;
      }
      final items = await HostedAuxParse.run(
        'nowquakeList',
        response.bodyBytes,
        _parseList,
      );
      if (_manualClose || !_currentSerial(serial)) return;
      if (items == null) {
        _completeListRequest(success: false);
        _log('首次列表响应格式错误');
        return;
      }
      for (final item in items) {
        final id = item['id']?.toString() ?? '';
        if (id.isNotEmpty) _putSummary(id, item);
      }
      _summariesById.remove('');
      _lastListFetchAt = DateTime.now();
      _completeListRequest(success: true);
      _emitSummaryList();
      _log('首次列表已加载: ${items.length} 条');
    } catch (error) {
      if (!_manualClose && _currentSerial(serial)) {
        _completeListRequest(success: false);
        _log('首次列表请求异常: $error');
      }
    } finally {
      if (_listLoadingSerial == serial) _listLoadingSerial = null;
    }
  }

  void _completeListRequest({required bool success}) {
    _listRequestCompleted = true;
    _listRequestSucceeded = success;
    onListAvailabilityChanged?.call();
  }

  Future<CencIrData?> requestDetail(String id) async {
    final normalizedId = id.trim();
    if (normalizedId.isEmpty || _manualClose) return null;
    final cached = _detailCache[normalizedId];
    final age = cached == null ? null : DateTime.now().difference(cached.fetchedAt);
    if (cached != null && age != null &&
        _policy(3, age.inMicroseconds, 0, age < _detailCacheTtl ? 1 : 0) == 1) {
      return cached.data;
    }
    if (cached != null) _detailCache.remove(normalizedId);
    try {
      final url = Uri.parse('$_baseUrl/event/$normalizedId');
      final reader =
          Zone.current[cut18DetailReaderKey]
              as Future<http.Response> Function(Uri)?;
      final response = await (reader == null ? http.get(url) : reader(url))
          .timeout(Duration(seconds: _policy(8, 1, 0, 15)));
      if (_manualClose) return null;
      if (_policy(2, response.statusCode, 0, response.statusCode == 200 ? 1 : 0) == 0) {
        _log('事件详情请求失败: id=$normalizedId HTTP ${response.statusCode}');
        return null;
      }
      final detail = await HostedAuxParse.run(
        'nowquakeDetail',
        response.bodyBytes,
        _parseDetail,
      );
      if (_manualClose || detail == null || detail.reportId.isEmpty)
        return null;
      _putDetail(
        detail.reportId,
        _NowQuakeDetailCacheEntry(detail, DateTime.now()),
      );
      return detail;
    } catch (error) {
      _log('事件详情请求异常: id=$normalizedId $error');
      return null;
    }
  }

  static Map<String, dynamic> summaryFromJson(Map<String, dynamic> json) {
    final id = json['eq_id']?.toString() ?? '';
    final location = json['hypocenter']?.toString() ?? '';
    final magnitude = json['magnitude'];
    return <String, dynamic>{
      'id': id,
      'uniEventId': id,
      'oriTime': json['happen_time']?.toString() ?? '',
      'shockTime': json['happen_time']?.toString() ?? '',
      'gmtCreate': json['update_time']?.toString() ?? '',
      'locName': location,
      'nameByInfo': NativeNowquakePolicy.enabled
          ? NativeNowquakePolicy.summaryName(location, magnitude?.toString())
          : location.isEmpty
              ? 'CENC 烈度速报'
              : '$location${magnitude == null ? '' : '$magnitude级地震'}',
      'magnitude': magnitude,
      'focDepth': json['depth'],
      'epiLat': json['latitude'],
      'epiLon': json['longitude'],
      'maxIntensity': json['maxintensity'],
      'maxForecastIntensity': json['maxforecastintensity'],
      '_source': 'nowquake',
    };
  }

  static UnifiedQuakeData? unifiedInfoFromJson(Map<String, dynamic> json) {
    final eventId = json['eq_id']?.toString().trim() ?? '';
    if (eventId.isEmpty) return null;

    final stations = json['stations'];
    double? stationMaxIntensity;
    if (stations is List && NativeNowquakePolicy.enabled) {
      stationMaxIntensity = NativeNowquakePolicy.maximum([
        for (final station in stations)
          if (station is Map)
            (double.tryParse((station['int'] ?? station['intensity'])?.toString() ?? '') ?? double.nan),
      ]);
    } else if (stations is List) {
      for (final station in stations) {
        if (station is! Map) continue;
        final value = double.tryParse(
          (station['int'] ?? station['intensity'])?.toString() ?? '',
        );
        if (value != null &&
            value.isFinite &&
            (stationMaxIntensity == null || value > stationMaxIntensity)) {
          stationMaxIntensity = value;
        }
      }
    }

    final converted = QuakeEventAdapter.convert('cencEqlist', {
      'eventId': eventId,
      'shockTime': json['happen_time']?.toString() ?? '',
      'createTime': json['update_time']?.toString() ?? '',
      'location': json['hypocenter']?.toString() ?? '',
      'magnitude': json['magnitude'],
      'depth': json['depth'],
      'latitude': json['latitude'],
      'longitude': json['longitude'],
      'maxIntensity': json['maxintensity'] ?? stationMaxIntensity,
    }, 1);
    if (converted == null) return null;

    return converted.copyWith(
      source: 'nowQuakeCencIr',
      titleText: '中国地震台网烈度速报',
      reportNumText: '',
      apiTypeLabel: 'NowQuake',
    );
  }

  void _emitSummaryList() {
    final items =
        _summariesById.values
            .map((item) => Map<String, dynamic>.from(item))
            .toList()
          ..sort(
            (a, b) => (b['oriTime']?.toString() ?? '').compareTo(
              a['oriTime']?.toString() ?? '',
            ),
          );
    onCencIrListUpdated?.call(items);
  }

  void _putSummary(String id, Map<String, dynamic> summary) {
    if (id.isEmpty) return;
    _summariesById.remove(id);
    _summariesById[id] = summary;
    while (_policy(4, _summariesById.length, 0, _summariesById.length > _summaryCacheLimit ? 1 : 0) == 1) {
      _summariesById.remove(_summariesById.keys.first);
    }
  }

  void _putDetail(String id, _NowQuakeDetailCacheEntry entry) {
    if (id.isEmpty) return;
    final now = entry.fetchedAt;
    _detailCache.removeWhere(
      (_, value) {
        final age = now.difference(value.fetchedAt);
        return _policy(3, age.inMicroseconds, 0, age < _detailCacheTtl ? 1 : 0) == 0;
      },
    );
    _detailCache.remove(id);
    _detailCache[id] = entry;
    while (_policy(4, _detailCache.length, 1, _detailCache.length > _detailCacheLimit ? 1 : 0) == 1) {
      _detailCache.remove(_detailCache.keys.first);
    }
  }

  @visibleForTesting
  int get summaryCacheSize => _summariesById.length;

  @visibleForTesting
  int get detailCacheSize => _detailCache.length;

  void _startWatchdog(int serial) {
    _watchdogTimer?.cancel();
    _watchdogTimer = Timer.periodic(Duration(seconds: _policy(8, 1, 0, 15)), (_) {
      if (_manualClose || !_currentSerial(serial)) return;
      final idle = DateTime.now().difference(_lastMessageAt);
      if (_policy(5, idle.inMicroseconds, 0, idle > const Duration(seconds: 90) ? 1 : 0) == 0) return;
      _log('WebSocket 超过 ${idle.inSeconds} 秒无数据，重新连接');
      _handleFailure(serial);
    });
  }

  void _handleFailure(int serial) {
    if (_manualClose || !_currentSerial(serial)) return;
    _connectionSerial++;
    _closeConnection();
    onStatusChanged?.call(SourceStatus.error);
    final delay = _retrySeconds;
    _retrySeconds = _policy(6, _retrySeconds, 0, (_retrySeconds + 1).clamp(3, 10));
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: delay), () {
      if (_manualClose) return;
      final nextSerial = ++_connectionSerial;
      onStatusChanged?.call(SourceStatus.connecting);
      _openSocket(nextSerial);
    });
  }

  void _closeConnection() {
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    unawaited(_socketSubscription?.cancel());
    _socketSubscription = null;
    try {
      unawaited(_channel?.sink.close());
    } catch (_) {}
    _channel = null;
    _receivedSocketPacket = false;
  }

  @override
  void disconnect() {
    _ownerEpoch++;
    _manualClose = true;
    _connectionSerial++;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _closeConnection();
    onStatusChanged?.call(SourceStatus.disconnected);
  }

  @override
  void dispose() {
    disconnect();
    super.dispose();
  }

  void _log(String message) {
    // ignore: avoid_print
    print('NowQuake: $message');
  }
}

class _NowQuakeDetailCacheEntry {
  const _NowQuakeDetailCacheEntry(this.data, this.fetchedAt);

  final CencIrData data;
  final DateTime fetchedAt;
}
