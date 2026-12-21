import 'dart:async';

import 'sources/api_json_decoder.dart';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'native_ntp_clock_anchor_stub.dart'
    if (dart.library.io) 'native_ntp_clock_anchor_io.dart';
import 'ntp_client_web.dart'
    if (dart.library.io) 'ntp_client_io.dart'
    as ntp_client;

enum NtpSyncState { local, synced, stale }

/// NTP时间同步服务
///
/// 该类提供网络时间协议(NTP)同步功能。
/// 用于校正设备本地时间与标准时间的偏差。
///
/// 主要功能：
/// - 同步NTP服务器时间
/// - 计算设备时间偏移量
/// - 提供修正后的当前时间
/// - 定时同步防止时钟漂移
///
/// 使用场景：
/// - 地震预警需要精确的时间同步
/// - 确保S波到达倒计时准确
/// - 多设备协同需要统一时间基准
class NtpService {
  static final NtpService _instance = NtpService._internal();
  factory NtpService() => _instance;
  NtpService._internal() : this._withHost(DateTime.now, null, null, null);

  @visibleForTesting
  NtpService.withTestHost(
    DateTime Function() wallClock,
    Future<int> Function(String, Duration) getOffset, {
    bool? useNative,
    int Function()? monotonicUs,
  }) : this._withHost(
         wallClock,
         getOffset,
         null,
         null,
         useNative: useNative,
         monotonicUs: monotonicUs,
       );

  /// The actual socket transport, confined to a loopback test port.
  @visibleForTesting
  NtpService.withTestUdp(
    int port, {
    bool? useNative,
    void Function(String)? recordAttempt,
    DateTime Function()? wallClock,
  }) : this._withHost(
         wallClock ?? DateTime.now,
         null,
         port,
         recordAttempt,
         useNative: useNative,
       );
  NtpService._withHost(
    this._wallClock,
    this._getOffset,
    this._loopbackPort,
    this._recordAttempt, {
    bool? useNative,
    int Function()? monotonicUs,
  }) : _requiresNativeClock = useNative ?? NativeNtpClockAnchor.supported,
       _monotonicUs = monotonicUs ?? _systemMonotonicUs() {
    if (_requiresNativeClock) {
      try {
        _nativeClock = NativeNtpClockAnchor();
      } on StateError catch (error) {
        _clockUnavailableReason = error.message;
        debugPrint('NTP clock disabled: $error');
      }
    }
  }

  static int Function() _systemMonotonicUs() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsedMicroseconds;
  }

  final int Function() _monotonicUs;
  final DateTime Function() _wallClock;
  final Future<int> Function(String, Duration)? _getOffset;
  final int? _loopbackPort;
  final void Function(String)? _recordAttempt;
  final bool _requiresNativeClock;
  NativeNtpClockAnchor? _nativeClock;
  String? _clockUnavailableReason;

  /// A native installation issue, distinct from unavailable network time.
  String? get clockUnavailableReason => _clockUnavailableReason;

  Future<int> _transportOffset(String server, Duration timeout) {
    if (_getOffset case final testOffset?) return testOffset(server, timeout);
    _recordAttempt?.call(server);
    final host = _loopbackPort == null ? server : '127.0.0.1';
    final port = _loopbackPort ?? 123;
    if (_requiresNativeClock) {
      final clock = _nativeClock!;
      return ntp_client.getNativeNtpOffset(
        lookUpAddress: host,
        timeout: timeout,
        port: port,
        wallClock: _wallClock,
        encode: clock.encodePacket,
        decode: clock.decodePacket,
      );
    }
    return ntp_client.getNtpOffset(
      lookUpAddress: host,
      timeout: timeout,
      port: port,
    );
  }

  static const Duration _syncInterval = Duration(hours: 1);
  static const Duration _retryDelay = Duration(seconds: 30);
  static const Duration _maxOffsetAge = Duration(hours: 6);
  static const Duration _httpTimeout = Duration(seconds: 5);
  static const List<String> _httpTimeUrls = [];
  static const List<String> _ntpServers = [
    'pool.ntp.org',
    'ntp.aliyun.com',
    'time.apple.com',
    'time.windows.com',
  ];

  /// 设备时间与NTP时间的偏移量（毫秒）
  ///
  /// 正值表示标准时间快于设备时间
  /// 负值表示标准时间慢于设备时间
  int _deviceOffset = 0;

  /// 是否已同步
  bool _isSynced = false;
  DateTime? _lastSyncedAt;
  Future<void>? _syncTask;
  Timer? _periodicTimer;
  Timer? _retryTimer;
  Timer? _nativeWake;
  int? _nativeWakeAt;
  final ValueNotifier<int> clockRevision = ValueNotifier(0);

  int get deviceOffset =>
      _requiresNativeClock ? (_nativeClock?.offset ?? 0) : _deviceOffset;

  /// Preserve the host's actual clock sample when starting a data isolate.
  void restoreClockSample(int offset, DateTime? syncedAt, bool synced) {
    if (_nativeClock case final clock?) {
      clock.restore(offset, syncedAt, synced);
      return;
    }
    if (_requiresNativeClock) return;
    _deviceOffset = offset;
    _lastSyncedAt = syncedAt;
    _isSynced = synced;
  }

  DateTime? get lastSyncedAt =>
      _requiresNativeClock ? _nativeClock?.sample : _lastSyncedAt;
  bool get hasUsableOffset => syncState != NtpSyncState.local;
  bool get isSynced => syncState == NtpSyncState.synced;

  NtpSyncState get syncState {
    if (_nativeClock case final clock?) {
      return NtpSyncState.values[clock.state(_wallClock())];
    }
    if (_requiresNativeClock) return NtpSyncState.local;
    if (!_hasUsableOffset) return NtpSyncState.local;
    return _isSynced ? NtpSyncState.synced : NtpSyncState.stale;
  }

  bool get _hasUsableOffset {
    final syncedAt = _lastSyncedAt;
    if (syncedAt == null) return false;
    return _wallClock().difference(syncedAt) <= _maxOffsetAge;
  }

  /// 获取经过修正后的当前时间
  ///
  /// 返回NTP校准后的时间
  DateTime get now {
    final localNow = _wallClock();
    if (_nativeClock case final clock?) {
      return localNow.add(
        Duration(milliseconds: clock.usableOffset(_wallClock())),
      );
    }
    if (_requiresNativeClock || !_hasUsableOffset) return localNow;
    return localNow.add(Duration(milliseconds: _deviceOffset));
  }

  /// 同步时间
  ///
  /// 优先使用参考项目同款 HTTP 时间接口，UDP NTP 不通时也能拿到稳定偏移。
  /// HTTP 接口失败后再尝试 NTP 服务器。
  ///
  /// [lookUpAddress] NTP服务器地址
  /// 常用服务器：
  /// - pool.ntp.org: NTP池，全球分布
  /// - time.apple.com: 苹果时间服务器
  /// - ntp.aliyun.com: 阿里云NTP服务器
  Future<void> syncTime({String lookUpAddress = 'pool.ntp.org'}) {
    if (_clockUnavailableReason != null) return Future<void>.value();
    return _syncTask ??= _performSync(lookUpAddress).whenComplete(() {
      _syncTask = null;
    });
  }

  Future<void> _performSync(String lookUpAddress) async {
    if (_nativeClock case final clock?) {
      clock.cancelRetry(_monotonicUs());
      _armNativeWake(clock);
    } else {
      _retryTimer?.cancel();
      _retryTimer = null;
    }
    Object? lastError;
    try {
      for (final url in _httpTimeUrls) {
        try {
          debugPrint('--- 正在同步 HTTP 时间自: $url ---');
          await _syncHttpTime(url);
          debugPrint('--- HTTP 时间同步成功! 当前偏移量: $deviceOffset ms ---');
          debugPrint('--- 修正后时间: ${now.toIso8601String()} ---');
          return;
        } catch (e) {
          lastError = e;
          debugPrint('--- HTTP 时间同步失败: $url $e ---');
        }
      }

      // Browsers cannot open the UDP socket used by NTP. Keep local time when
      // the HTTP endpoint is unavailable and retry on the next interval.
      if (kIsWeb) {
        throw lastError ?? StateError('HTTP time source unavailable');
      }

      final attempts = _requiresNativeClock
          ? _nativeClock!.serverAttempts(lookUpAddress)
          : _legacyServerAttempts(lookUpAddress);
      for (final (:server, :timeout) in attempts) {
        try {
          debugPrint('--- 正在同步 NTP 时间自: $server ---');
          final offset = await _transportOffset(server, timeout);

          _applyOffset(offset);

          debugPrint('--- NTP 同步成功! 当前偏移量: $deviceOffset ms ---');
          debugPrint('--- 修正后时间: ${now.toIso8601String()} ---');
          return;
        } catch (e) {
          lastError = e;
          debugPrint('--- NTP 同步失败: $server $e ---');
        }
      }

      throw lastError ?? StateError('所有时间同步源均失败');
    } catch (e) {
      debugPrint('--- 时间同步失败: $e ---');
      if (_nativeClock case final clock?) {
        clock.fail();
      } else {
        _isSynced = false;
      }
      clockRevision.value++;
      _scheduleRetry();
    }
  }

  static Iterable<({String server, Duration timeout})> _legacyServerAttempts(
    String requested,
  ) sync* {
    const timeout = Duration(seconds: 5);
    yield (server: requested, timeout: timeout);
    for (final server in _ntpServers.where((server) => server != requested)) {
      yield (server: server, timeout: timeout);
    }
  }

  Future<void> _syncHttpTime(String url) async {
    final startedAt = _wallClock();
    final response = await http.get(Uri.parse(url)).timeout(_httpTimeout);
    final endedAt = _wallClock();
    if (response.statusCode != 200) {
      throw StateError('HTTP ${response.statusCode}');
    }

    final decoded = decodeApiJsonResponse(response);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('时间接口返回格式无效');
    }
    final rawMs = decoded['unixtime_ms'];
    final serverMs = rawMs is num
        ? rawMs.round()
        : int.tryParse(rawMs?.toString() ?? '');
    if (serverMs == null || serverMs <= 0) {
      throw const FormatException('时间接口缺少 unixtime_ms');
    }

    final localMidpointMs =
        (startedAt.millisecondsSinceEpoch + endedAt.millisecondsSinceEpoch) ~/
        2;
    _applyOffset(serverMs - localMidpointMs);
  }

  void _applyOffset(int offset) {
    if (_nativeClock case final clock?) {
      clock.accept(offset, _wallClock());
    } else {
      _deviceOffset = offset;
      _isSynced = true;
      _lastSyncedAt = _wallClock();
    }
    clockRevision.value++;
  }

  void _armNativeWake(NativeNtpClockAnchor clock) {
    final now = _monotonicUs();
    final deadline = clock.wakeAt(now);
    if (deadline == _nativeWakeAt) return;
    _nativeWake?.cancel();
    _nativeWakeAt = deadline;
    if (deadline == null) {
      _nativeWake = null;
      return;
    }
    final remainingUs = deadline - now;
    // The VM's OS timer may truncate to milliseconds. Round the single
    // requested wait up rather than loop if it cannot represent the deadline.
    final delayMs = remainingUs <= 0 ? 0 : (remainingUs + 999) ~/ 1000;
    _nativeWake = Timer(Duration(milliseconds: delayMs), () {
      _nativeWake = null;
      _nativeWakeAt = null;
      if (clock.takeWake(_monotonicUs())) syncTime();
      _armNativeWake(clock);
    });
  }

  void _scheduleRetry() {
    if (_nativeClock case final clock?) {
      clock.scheduleRetry(_monotonicUs());
      _armNativeWake(clock);
      return;
    }
    if (_retryTimer?.isActive == true) return;
    _retryTimer = Timer(_retryDelay, () {
      _retryTimer = null;
      syncTime();
    });
  }

  /// 启动定时同步任务
  ///
  /// 建议每小时执行一次，防止系统时钟漂移。
  /// 立即执行一次同步，然后每小时重复。
  void startPeriodicSync() {
    if (_nativeClock case final clock?) {
      if (clock.hasPeriodic) return;
      syncTime();
      clock.startPeriodic(_monotonicUs());
      _armNativeWake(clock);
      return;
    }
    if (_clockUnavailableReason != null || _periodicTimer?.isActive == true) {
      return;
    }
    syncTime();
    _periodicTimer = Timer.periodic(_syncInterval, (timer) {
      syncTime();
    });
  }
}
