import '../debug/network_trace.dart';
import 'dart:async';
import 'api_json_decoder.dart';
import '../native_jian_connection.dart';
import 'source_socket_error.dart';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'source_socket.dart';
import 'source_connection_lifecycle.dart';
import '../jian_auth_service.dart';
import '../jian_auth_retry_policy.dart';
import '../epicenter_region_service.dart';

import '../../models/jian_sources.dart';
import '../../models/tsunami_message.dart';
import '../../models/source_status.dart';
import '../../models/source_credential_info.dart';
import '../quake_event_adapter.dart';
import 'base_source.dart';

typedef JianSocketFactory =
    WebSocketChannel Function(Uri uri, {Map<String, dynamic>? headers});

/// One aggregate connection, owned by the existing foreground/background
/// source manager. Emits unified earthquakes and JMA tsunami bulletins;
/// no UI, audio or map callbacks.
class JianService extends BaseSourceService {
  JianService({
    JianSocketFactory? socketFactory,
    DateTime Function()? now,
    JianCredentialStore? credentialStore,
    JianAuthService? authService,
    JianAuthRetryPolicy? retryPolicy,
    this.legacyReportDispatchForTest = false,
    this.legacyHistoryPlanForTest = false,
    this.nativeTransportLifecycleForTest,
    this.legacyJmaCatalogClockForTest = false,
    this.legacyOrdinaryCatalogClockForTest = false,
    this.legacyOrdinaryCatalogValuesForTest = false,
    this.legacyOrdinaryCatalogIdentityForTest = false,
    this.legacyOrdinaryCatalogMaxIntensityForTest = false,
    this.legacyOrdinaryEastAsiaLocationForTest = false,
    this.legacyOrdinaryGeographicLocationForTest = false,
    this.legacyEewSourceFieldsForTest = false,
    this.legacyEewIdentityForTest = false,
    this.legacyEewMaxIntensityForTest = false,
    this.legacyEewLocationForTest = false,
    this.legacyKmaReportedAreasForTest = false,
  }) : _socketFactory = socketFactory ?? (kIsWeb ? _webSocket : _nativeSocket),
       _credentialStore = credentialStore ?? JianCredentialStore(),
       _authService = authService ?? JianAuthService(),
       _retryPolicy = retryPolicy ?? JianAuthRetryPolicy(),
       _now = now ?? DateTime.now;

  @visibleForTesting
  final bool legacyReportDispatchForTest;
  @visibleForTesting
  final bool legacyHistoryPlanForTest;
  @visibleForTesting
  final bool legacyJmaCatalogClockForTest;
  @visibleForTesting
  final bool legacyOrdinaryCatalogClockForTest;
  @visibleForTesting
  final bool legacyOrdinaryCatalogValuesForTest;
  @visibleForTesting
  final bool legacyOrdinaryCatalogIdentityForTest;
  @visibleForTesting
  final bool legacyOrdinaryCatalogMaxIntensityForTest;
  @visibleForTesting
  final bool legacyOrdinaryEastAsiaLocationForTest;
  @visibleForTesting
  final bool legacyOrdinaryGeographicLocationForTest;
  @visibleForTesting
  final bool legacyEewSourceFieldsForTest;
  @visibleForTesting
  final bool legacyEewIdentityForTest;
  @visibleForTesting
  final bool legacyEewMaxIntensityForTest;
  @visibleForTesting
  final bool legacyEewLocationForTest;
  @visibleForTesting
  final bool legacyKmaReportedAreasForTest;

  bool get _nativeKmaReportedAreas =>
      NativeJianConnection.windowsReportDispatch && !legacyKmaReportedAreasForTest;

  bool get _nativeEewLocation =>
      NativeJianConnection.windowsReportDispatch && !legacyEewLocationForTest;

  bool get _nativeEewMaxIntensity =>
      NativeJianConnection.windowsReportDispatch && !legacyEewMaxIntensityForTest;

  bool get _nativeEewIdentity =>
      NativeJianConnection.windowsReportDispatch && !legacyEewIdentityForTest;

  bool get _nativeEewSourceFields =>
      NativeJianConnection.windowsReportDispatch && !legacyEewSourceFieldsForTest;

  bool get _nativeOrdinaryGeographicLocation =>
      NativeJianConnection.windowsReportDispatch && !legacyOrdinaryGeographicLocationForTest;

  bool get _nativeOrdinaryEastAsiaLocation =>
      NativeJianConnection.windowsReportDispatch && !legacyOrdinaryEastAsiaLocationForTest;

  bool get _nativeOrdinaryCatalogMaxIntensity =>
      NativeJianConnection.windowsReportDispatch && !legacyOrdinaryCatalogMaxIntensityForTest;

  bool get _nativeOrdinaryCatalogIdentity =>
      NativeJianConnection.windowsReportDispatch && !legacyOrdinaryCatalogIdentityForTest;

  bool get _nativeOrdinaryCatalogValues =>
      NativeJianConnection.windowsReportDispatch && !legacyOrdinaryCatalogValuesForTest;

  bool get _nativeOrdinaryCatalogClock =>
      NativeJianConnection.windowsReportDispatch && !legacyOrdinaryCatalogClockForTest;

  bool get _nativeJmaCatalogClock =>
      NativeJianConnection.windowsReportDispatch && !legacyJmaCatalogClockForTest;

  bool get _nativeHistoryPlan =>
      NativeJianConnection.windowsReportDispatch && !legacyHistoryPlanForTest;

  bool get _nativeReportDispatch =>
      NativeJianConnection.windowsReportDispatch && !legacyReportDispatchForTest;

  @visibleForTesting
  final bool? nativeTransportLifecycleForTest;
  static const _transportCandidate = bool.fromEnvironment(
    'RQ_JIAN_TRANSPORT_LIFECYCLE_RUST_CANDIDATE',
  );
  bool get _nativeTransportLifecycle => NativeJianConnection.windowsReportDispatch &&
      (nativeTransportLifecycleForTest ?? _transportCandidate);
  int? _nativeWatchdogCheckedAtUs;
  int? _nativeWatchdogResumeUntilUs;

  Future<void> _waitForTransportReady(Future<void> ready) {
    if (!_nativeTransportLifecycle) {
      return sourceReady(ready, const Duration(seconds: 20));
    }
    final plan = NativeJianConnection.prepare({
      'op': 'transportTiming', 'stage': 'ready',
    }) as List;
    final timeout = Duration(milliseconds: plan[0] as int);
    final deadline = DateTime.now().add(timeout);
    return ready.timeout(timeout, onTimeout: () {
      final resume = NativeJianConnection.prepare({
        'op': 'transportReadyResume',
        'lateUs': DateTime.now().difference(deadline).inMicroseconds,
      }) == true;
      if (resume) return ready.timeout(Duration(milliseconds: plan[1] as int));
      throw TimeoutException('Source handshake timed out', timeout);
    });
  }

  void _resetTransportWatchdog(DateTime at) {
    if (!_nativeTransportLifecycle) {
      _activityWatchdog.reset(at);
      return;
    }
    _nativeWatchdogCheckedAtUs = at.microsecondsSinceEpoch;
    _nativeWatchdogResumeUntilUs = null;
  }

  bool _transportIsStale() {
    if (!_nativeTransportLifecycle) {
      return _activityWatchdog.mayDeclareStale(_now()) &&
          _now().difference(_lastFrameAt!) > const Duration(seconds: 90);
    }
    final checkedAt = _now().microsecondsSinceEpoch;
    final watchdog = NativeJianConnection.prepare({
      'op': 'transportWatchdog',
      'nowUs': checkedAt,
      'previousUs': _nativeWatchdogCheckedAtUs,
      'resumeUntilUs': _nativeWatchdogResumeUntilUs,
    }) as List;
    _nativeWatchdogCheckedAtUs = checkedAt;
    _nativeWatchdogResumeUntilUs = watchdog[0] as int?;
    return watchdog[1] == true &&
        NativeJianConnection.prepare({
          'op': 'transportStale',
          'idleUs': _now().difference(_lastFrameAt!).inMicroseconds,
        }) == true;
  }

  static WebSocketChannel _nativeSocket(
    Uri uri, {
    Map<String, dynamic>? headers,
  }) => connectSourceSocket(
    uri,
    headers: headers,
    connectTimeout: const Duration(seconds: 20),
  );
  static WebSocketChannel _webSocket(
    Uri uri, {
    Map<String, dynamic>? headers,
  }) => WebSocketChannel.connect(uri);
  final JianCredentialStore _credentialStore;
  final JianAuthService _authService;
  final JianAuthRetryPolicy _retryPolicy;
  String? _refreshToken;
  int _retryRevision = 0;
  bool _confirmedAuth = false, _resumeAuthorization = false;
  JianAuthStatus authStatus = JianAuthStatus.anonymous;
  SourceStatus connectionStatus = SourceStatus.disconnected;
  @override
  String get authenticationStatus => authStatus.name;
  SourceCredentialInfo _credentialInfo = const SourceCredentialInfo();
  @override
  SourceCredentialInfo get credentialInfo => _credentialInfo;

  static const sourceName = 'Jian Project';
  static const enabledPreferenceKey = 'api_source_jian_enabled';
  static const retryAfterPreferenceKey = 'jian_retry_after_ms';
  static const defaultServerPreferenceKey = 'jian_default_server_index';
  static List<String> get serverOptions => [
    for (var index = 0; index < 2; index++)
      Uri.parse(
        (NativeJianConnection.prepare({
                  'op': 'endpoint',
                  'index': index,
                  'path': '/all',
                })
                as Map)['url']
            as String,
      ).host,
  ];
  static final endpoint = Uri.parse('wss://api.sismotide.top/all');
  int _defaultEndpointIndex = 0;
  int _endpointIndex = 0;
  Uri get activeEndpoint => Uri.parse(
    (NativeJianConnection.prepare({
              'op': 'endpoint',
              'index': _endpointIndex,
              'path': '/all',
            })
            as Map)['url']
        as String,
  );
  static const historyTypes = ['cenc', 'cwa', 'jma', 'kma', 'usgs', 'emsc'];

  final JianSocketFactory _socketFactory;
  final DateTime Function() _now;
  WebSocketChannel? _socket;
  final _closing = SourceConnectionBarrier();
  final _activityWatchdog = SourceActivityWatchdog(const Duration(seconds: 30));
  StreamSubscription<dynamic>? _subscription;
  Timer? _retryTimer;
  Timer? _heartbeatTimer;
  Timer? _historyTimer;
  DateTime? _lastFrameAt;
  DateTime? _connectedAt;
  DateTime? _nextAttemptAt;
  bool _enabled = false;
  bool _disposed = false;
  int _generation = 0;
  int _failures = 0;
  bool _requestedHistory = false;
  String? lastError;
  final Set<String> _ignoredTypes = {};
  Set<String> get ignoredTypes => Set.unmodifiable(_ignoredTypes);

  @override
  String get name => sourceName;

  void updateStatus(SourceStatus status) {
    NetworkDiagnostic.event("jian_policy", _generation, "status", {
      "status": status.name,
      "authentication": authStatus.name,
      "error": lastError,
    });
    connectionStatus = status;
    onStatusChanged?.call(status);
  }

  void reloadCredentials() {
    final reconnect = _enabled;
    _resumeAuthorization = true;
    disconnect();
    if (reconnect) connect();
  }

  /// Changes connection priority without resuming rejected credentials or
  /// clearing the persisted authorization cooldown.
  void setDefaultServerIndex(int index) {
    if (_disposed || index < 0 || index >= serverOptions.length) return;
    final changed = _defaultEndpointIndex != index || _endpointIndex != index;
    _defaultEndpointIndex = index;
    if (!changed) return;
    if (_enabled &&
        _socket == null &&
        _retryTimer?.isActive != true &&
        lastError != null) {
      return;
    }
    ++_generation;
    _closeConnection();
    _endpointIndex = index;
    if (_enabled) unawaited(_open());
  }

  @override
  void connect() {
    if (_disposed || _enabled) return;
    if (_nativeTransportLifecycle) {
      try {
        if (NativeJianConnection.prepare({'op': 'transportLifecycleVersion'}) != 1) {
          throw StateError('unsupported version');
        }
      } catch (error) {
        throw StateError('Required native JIAN transport lifecycle ABI unavailable: $error');
      }
    }
    if (_nativeReportDispatch) {
      try {
        if (NativeJianConnection.prepare({'op': 'reportDispatchVersion'}) != 1) {
          throw StateError('Unexpected dispatch version');
        }
      } catch (error) {
        throw StateError('Required native JIAN report dispatch ABI unavailable: $error');
      }
    }
    if (_nativeHistoryPlan) {
      try {
        if (NativeJianConnection.prepare({'op': 'historyPlanVersion'}) != 1) {
          throw StateError('Unexpected history plan version');
        }
      } catch (error) {
        throw StateError('Required native JIAN history plan ABI unavailable: $error');
      }
    }
    if (_nativeJmaCatalogClock) {
      try {
        if (NativeJianConnection.prepare({'op': 'jmaCatalogClockVersion'}) != 1) {
          throw StateError('Unexpected JMA catalog clock version');
        }
      } catch (error) {
        throw StateError('Required native JIAN JMA catalog clock ABI unavailable: $error');
      }
    }
    if (_nativeOrdinaryCatalogClock) {
      try {
        if (NativeJianConnection.prepare({'op': 'ordinaryCatalogClockVersion'}) != 1) {
          throw StateError('Unexpected ordinary catalog clock version');
        }
      } catch (error) {
        throw StateError('Required native JIAN ordinary catalog clock ABI unavailable: $error');
      }
    }
    if (_nativeOrdinaryCatalogValues) {
      try {
        if (NativeJianConnection.prepare({'op': 'ordinaryCatalogValuesVersion'}) != 1) {
          throw StateError('Unexpected ordinary catalog value version');
        }
      } catch (error) {
        throw StateError('Required native JIAN ordinary catalog values ABI unavailable: $error');
      }
    }
    if (_nativeOrdinaryCatalogIdentity) {
      try {
        if (NativeJianConnection.prepare({'op': 'ordinaryCatalogIdentityVersion'}) != 1) {
          throw StateError('Unexpected ordinary catalog identity version');
        }
      } catch (error) {
        throw StateError('Required native JIAN ordinary catalog identity ABI unavailable: $error');
      }
    }
    if (_nativeOrdinaryCatalogMaxIntensity) {
      try {
        if (NativeJianConnection.prepare({'op': 'ordinaryCatalogMaxIntensityVersion'}) != 1) {
          throw StateError('Unexpected ordinary catalog intensity version');
        }
      } catch (error) {
        throw StateError('Required native JIAN ordinary catalog max intensity ABI unavailable: $error');
      }
    }
    if (_nativeOrdinaryEastAsiaLocation) {
      try {
        if (NativeJianConnection.prepare({'op': 'ordinaryEastAsiaLocationVersion'}) != 1) {
          throw StateError('Unexpected ordinary location version');
        }
      } catch (error) {
        throw StateError('Required native JIAN ordinary East Asia location ABI unavailable: $error');
      }
    }
    if (_nativeOrdinaryGeographicLocation) {
      try {
        if (NativeJianConnection.prepare({'op': 'ordinaryGeographicLocationVersion'}) != 1) {
          throw StateError('Unexpected ordinary geographic location version');
        }
      } catch (error) {
        throw StateError('Required native JIAN ordinary geographic location ABI unavailable: $error');
      }
    }
    if (_nativeEewSourceFields) {
      try {
        if (NativeJianConnection.prepare({'op': 'eewSourceFieldsVersion'}) != 1) {
          throw StateError('Unexpected EEW source fields version');
        }
      } catch (error) {
        throw StateError('Required native JIAN EEW source fields ABI unavailable: $error');
      }
    }
    if (_nativeEewIdentity) {
      try {
        if (NativeJianConnection.prepare({'op': 'eewIdentityVersion'}) != 1) {
          throw StateError('Unexpected EEW identity version');
        }
      } catch (error) {
        throw StateError('Required native JIAN EEW identity ABI unavailable: $error');
      }
    }
    if (_nativeEewMaxIntensity) {
      try {
        if (NativeJianConnection.prepare({'op': 'eewMaxIntensityVersion'}) != 1) {
          throw StateError('Unexpected EEW maximum intensity version');
        }
      } catch (error) {
        throw StateError('Required native JIAN EEW maximum intensity ABI unavailable: $error');
      }
    }
    if (_nativeEewLocation) {
      try {
        if (NativeJianConnection.prepare({'op': 'eewLocationVersion'}) != 1) {
          throw StateError('Unexpected EEW location version');
        }
      } catch (error) {
        throw StateError('Required native JIAN EEW location ABI unavailable: $error');
      }
    }
    if (_nativeKmaReportedAreas) {
      try {
        if (NativeJianConnection.prepare({'op': 'kmaReportedAreasVersion'}) != 1) {
          throw StateError('Unexpected KMA reported areas version');
        }
      } catch (error) {
        throw StateError('Required native JIAN KMA reported areas ABI unavailable: $error');
      }
    }
    _enabled = true;
    _endpointIndex = _defaultEndpointIndex;
    unawaited(_open());
  }

  Future<void> _open() async {
    final generation = ++_generation;
    NetworkDiagnostic.event("jian_policy", generation, "open_requested", {});
    try {
      await _closing.wait();
      if (!_isCurrent(generation)) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (!_isCurrent(generation)) return;
      JianCredential credential;
      try {
        credential = await _credentialStore.readCredential();
      } catch (_) {
        throw const JianAuthException('storage');
      }
      if (!_isCurrent(generation)) return;
      _credentialInfo = SourceCredentialInfo(
        configured: credential.token.isNotEmpty,
        expiresAt: credential.expiresAt,
      );
      if (credential.token.isEmpty) {
        authStatus = JianAuthStatus.unconfigured;
        lastError = const JianAuthException('credential_required').message;
        updateStatus(SourceStatus.error);
        return;
      }
      if (credential.expiresAt != null &&
          !credential.expiresAt!.isAfter(_now().toUtc())) {
        throw const JianAuthException('expired_refresh_token');
      }
      _refreshToken = credential.token;
      JianAuthRetryState retryState;
      try {
        if (_resumeAuthorization) {
          _resumeAuthorization = false;
          await _retryPolicy.resume(credential.token);
        }
        retryState = await _retryPolicy.read(credential.token);
      } catch (_) {
        throw const JianAuthException('retry_storage');
      }
      if (!_isCurrent(generation)) return;
      if (retryState.blocked)
        throw const JianAuthException('auth_retry_exhausted');
      _retryRevision = retryState.revision;
      _confirmedAuth = false;
      final policyDeadline = retryState.nextAttemptAt;
      if (policyDeadline != null &&
          (_nextAttemptAt == null || policyDeadline.isAfter(_nextAttemptAt!))) {
        _nextAttemptAt = policyDeadline;
      }
      final saved = prefs.getInt(retryAfterPreferenceKey);
      if (saved != null) {
        final savedTime = DateTime.fromMillisecondsSinceEpoch(saved);
        if (_nextAttemptAt == null || savedTime.isAfter(_nextAttemptAt!)) {
          _nextAttemptAt = savedTime;
        }
      }
      final wait = _nextAttemptAt?.difference(_now());
      if (wait != null && wait > Duration.zero) {
        NetworkDiagnostic.event("jian_policy", generation, "waiting_cooldown", {
          "nextAttemptUtc": _nextAttemptAt?.toUtc().toIso8601String(),
          "waitMs": wait.inMilliseconds,
        });
        updateStatus(SourceStatus.error);
        _retryTimer = Timer(wait, () => unawaited(_open()));
        return;
      }
      // Persist attempt spacing across settings reloads and isolate restarts.
      _nextAttemptAt = _now().add(const Duration(seconds: 45));
      await prefs.setInt(
        retryAfterPreferenceKey,
        _nextAttemptAt!.millisecondsSinceEpoch,
      );
      if (!_isCurrent(generation)) return;
      authStatus = JianAuthStatus.authenticating;
      updateStatus(SourceStatus.connecting);
      _requestedHistory = false;
      final refreshToken = credential.token;
      NetworkDiagnostic.event(
        "jian_policy",
        generation,
        "access_exchange_requested",
        {},
      );
      final destination = activeEndpoint;
      _authService.selectApiEndpoint(destination);
      final access = await _authService.accessTokenCredential(refreshToken);
      NetworkDiagnostic.event(
        "jian_policy",
        generation,
        "access_exchange_succeeded",
        {"expiresUtc": access.expiresAt?.toUtc().toIso8601String()},
      );
      if (!_isCurrent(generation)) return;
      final refreshExpiry = access.refreshExpiresAt;
      if (refreshExpiry != null) {
        _credentialInfo = SourceCredentialInfo(
          configured: true,
          expiresAt: refreshExpiry,
        );
        try {
          await _credentialStore.updateExpiry(refreshToken, refreshExpiry);
        } catch (_) {
          // Server metadata remains usable for this session if saving fails.
          debugPrint('Jian Project: 无法保存长期凭证到期时间');
        }
        if (!_isCurrent(generation)) return;
      }
      if (access.expiresAt == null ||
          !access.expiresAt!.isAfter(
            _now().toUtc().add(const Duration(seconds: 30)),
          )) {
        throw const JianAuthException('expired_access_token');
      }
      if (refreshExpiry != null && !refreshExpiry.isAfter(_now().toUtc())) {
        throw const JianAuthException('expired_refresh_token');
      }
      final socket = _socketFactory(
        destination,
        headers: {'Authorization': 'Bearer ${access.token}'},
      );
      _socket = socket;
      _subscription = socket.stream.listen(
        (message) {
          if (!_isCurrent(generation)) return;
          _lastFrameAt = _now();
          _receive(message, generation);
        },
        onError: (Object error) => _transportFailed(generation, error),
        onDone: () => _transportFailed(generation),
      );
      await _waitForTransportReady(socket.ready);
      if (!_isCurrent(generation)) return;
      // Browser clients connect from their own IP and authenticate within the
      // 15-second window allowed by Jian; shared server-IP relays hit IP limits.
      if (!access.expiresAt!.isAfter(
        _now().toUtc().add(const Duration(seconds: 5)),
      )) {
        throw const JianAuthException('expired_access_token');
      }
      if (kIsWeb) socket.sink.add(access.token);
      _connectedAt = _now();
      _lastFrameAt ??= _connectedAt;
      authStatus = JianAuthStatus.authenticated;
      lastError = null;
      updateStatus(SourceStatus.connected);
      _resetTransportWatchdog(_now());
      final period = _nativeTransportLifecycle
          ? Duration(milliseconds: NativeJianConnection.prepare({
              'op': 'transportTiming', 'stage': 'heartbeat',
            }) as int)
          : const Duration(seconds: 30);
      _heartbeatTimer = Timer.periodic(period, (_) {
        if (!_isCurrent(generation)) return;
        if (_transportIsStale()) {
          _failed(generation, '超过 90 秒未收到数据');
          return;
        }
        try {
          socket.sink.add('ping');
        } catch (error) {
          _failed(generation, '心跳发送失败');
        }
      });
    } on JianAuthException catch (error) {
      await _authFailed(generation, error);
    } catch (error) {
      _transportFailed(generation, error);
    }
  }

  bool _isCurrent(int generation) => _nativeTransportLifecycle
      ? NativeJianConnection.prepare({
          'op': 'transportCurrent', 'enabled': _enabled,
          'disposed': _disposed, 'generation': generation,
          'owner': _generation,
        }) == true
      : _enabled && !_disposed && generation == _generation;

  void _transportFailed(int generation, [Object? error]) {
    if (!_isCurrent(generation)) return;
    final auth = JianAuthService.transportAuthFailure(
      error == null ? _socket?.closeCode : sourceSocketStatusCode(error),
    );
    if (auth != null) {
      unawaited(_authFailed(generation, auth));
    } else {
      _failed(generation, 'Jian 连接失败');
    }
  }

  void _receive(dynamic message, int generation) {
    try {
      final decoded = message is String
          ? decodeApiJson(message)
          : decodeApiJsonBytes(message as List<int>);
      if (decoded is! Map) return;
      final frame = Map<String, dynamic>.from(decoded);
      final type = frame['type']?.toString() ?? '';
      if (frame['ok'] == false ||
          frame['error'] != null && frame['code'] is num) {
        unawaited(
          _authFailed(generation, JianAuthException.fromResponse(frame)),
        );
        return;
      }
      if (type == 'error') {
        final error = frame['message']?.toString() ?? '服务器拒绝连接';
        _failed(
          generation,
          error.contains('封禁') ? 'Jian IP 已被封禁' : 'Jian 服务器拒绝连接',
          cooldown: Duration(minutes: error.contains('封禁') ? 24 * 60 : 5),
          retry: !error.contains('封禁'),
          switchEndpoint: false,
        );
        return;
      }
      if (!_confirmedAuth &&
          (type == 'all' ||
              ((jianEarthquakeSources.containsKey(type) ||
                      type == 'jma-tsunami') &&
                  frame['Data'] is Map))) {
        _confirmedAuth = true;
        final token = _refreshToken;
        if (token != null)
          unawaited(
            _retryPolicy.accepted(token, _retryRevision).catchError((Object _) {
              debugPrint('Jian Project: 无法更新鉴权恢复记录');
            }),
          );
      }
      if (_nativeReportDispatch) {
        _dispatchNativeReport(type, frame, generation);
        return;
      }
      if (type == 'heartbeat' || type == 'pong') return;
      if (type == 'all') {
        for (final entry in frame.entries) {
          // The documented/live protocol uses U+FF1A, not ASCII ':'.
          final match = RegExp(r'^source[:：](.+)$').firstMatch(entry.key);
          if (match == null || entry.value is! Map) continue;
          _emitPayload(
            match.group(1)!,
            (entry.value as Map)['Data'],
            snapshot: true,
          );
        }
        _requestHistory(generation);
      } else if (type.endsWith('list_response')) {
        final source = type.substring(0, type.length - 'list_response'.length);
        if (frame['Data'] is List) {
          for (final item in frame['Data'] as List) {
            _emitPayload(source, item, history: true);
          }
        }
      } else {
        _emitPayload(type, frame['Data']);
      }
    } catch (error) {
      lastError = 'Jian 报文解析失败';
      debugPrint('Jian Project: $lastError');
    }
  }

  void _dispatchNativeReport(
    String type,
    Map<String, dynamic> frame,
    int generation,
  ) {
    final plan = NativeJianConnection.prepare({
      'op': 'reportDispatch',
      'type': type,
    }) as Map;
    switch (plan['mode']) {
      case 'ignore':
        return;
      case 'snapshot':
        for (final entry in frame.entries) {
          final body = entry.value;
          if (body is! Map) continue;
          final source = NativeJianConnection.prepare({
            'op': 'snapshotEntry', 'key': entry.key,
          }) as String?;
          if (source != null) {
            _emitPayload(source, body['Data'], snapshot: true);
          }
        }
        _requestHistory(generation);
        return;
      case 'history':
        final data = frame['Data'];
        if (data is List) {
          for (final item in data) {
            _emitPayload(plan['source'] as String, item, history: true);
          }
        }
        return;
      case 'live':
        _emitPayload(plan['source'] as String, frame['Data']);
        return;
      default:
        throw StateError('Unknown native JIAN report dispatch mode');
    }
  }

  void _emitPayload(
    String type,
    dynamic payload, {
    bool snapshot = false,
    bool history = false,
  }) {
    if (type == 'jma-tsunami') {
      if (payload is! Map || history) return;
      final generation = _generation;
      unawaited(
        TsunamiMessage.parseJmaSourceAsync(
              'jian',
              Map<String, dynamic>.from(payload),
            )
            .then((message) {
              if (!_disposed && generation == _generation)
                emitTsunami(message.copyWith(isInitialSnapshot: snapshot));
            })
            .catchError((Object error) {
              lastError = '$type 报文解析失败: $error';
              debugPrint('Jian Project: $lastError');
            }),
      );
      return;
    }
    if (!jianEarthquakeSources.containsKey(type)) {
      _ignoredTypes.add(type);
      return;
    }
    if (payload is! Map) return;
    try {
      final useEewFields = _nativeEewSourceFields && jianEewTypes.contains(type);
      Map<String, dynamic>? nativeEew;
      Map<String, dynamic> eewFields() =>
          nativeEew ??= _projectEewSourceFields(type, payload);
      final event = QuakeEventAdapter.convertJian(
        type,
        Map<String, dynamic>.from(payload),
        isHistory: history || (snapshot && !jianEewTypes.contains(type)),
        isSnapshot: snapshot,
        projectCatalogClocks: useEewFields
            ? () => eewFields()['clocks'] as Map<String, dynamic>
            : (type == 'jma'
            ? _nativeJmaCatalogClock
            : _nativeOrdinaryCatalogClock && !jianEewTypes.contains(type)) ? () {
          const fields = ['originTime', 'reportTime'];
          return NativeJianConnection.prepare({
            'op': type == 'jma' ? 'jmaCatalogClock' : 'ordinaryCatalogClock',
            'source': type,
            'clockNumbers': {
              for (final key in fields)
                if (payload[key] is num) key: payload[key],
            },
            'clockTexts': {
              for (final key in fields)
                if (payload[key] != null && payload[key] is! num)
                  key: payload[key].toString().codeUnits,
            },
          }) as Map<String, dynamic>;
        } : null,
        projectCatalogValues: useEewFields
            ? () => eewFields()['values'] as Map<String, dynamic>
            : _nativeOrdinaryCatalogValues && !jianEewTypes.contains(type) ? () {
          const fields = ['magnitude', 'depth', 'latitude', 'longitude'];
          return NativeJianConnection.prepare({
            'op': 'ordinaryCatalogValues',
            'source': type,
            'magnitudeUnknown': payload['magnitudeUnknown'] == true,
            'hypocenterUnknown': payload['hypocenterUnknown'] == true,
            'numbers': {
              for (final key in fields)
                if (payload[key] case final num value when value.isFinite) key: value,
            },
            'texts': {
              for (final key in fields)
                if (payload[key] case final String value) key: value.codeUnits,
            },
          }) as Map<String, dynamic>;
        } : null,
        projectCatalogIdentity: (jianEewTypes.contains(type)
            ? _nativeEewIdentity : _nativeOrdinaryCatalogIdentity) ? () {
          Map<String, Object?>? wireScalar(Object? value) => switch (value) {
            null => null,
            num v when v.isFinite => {'numeric': v},
            num _ => {'nonfinite': true},
            String v => {'text': v.codeUnits},
            _ => {},
          };
          return NativeJianConnection.prepare({
            'op': jianEewTypes.contains(type) ? 'eewIdentity' : 'ordinaryCatalogIdentity',
            'source': type,
            'id': payload['id']?.toString().codeUnits,
            'review': payload['infoTypeName']?.toString().codeUnits,
            'info': payload['infoType']?.toString().codeUnits,
            'infoIsString': payload['infoType'] is String,
            'serial': wireScalar(payload['serial']),
            'number': wireScalar(payload['number']),
            'training': payload['isTraining'] == true,
            'cancel': payload['isCancel'] == true,
            'final': payload['isFinal'] == true,
            'warn': payload['isWarn'] == true,
          }) as Map<String, dynamic>;
        } : null,
        projectCatalogMaxIntensity: (jianEewTypes.contains(type)
            ? _nativeEewMaxIntensity : _nativeOrdinaryCatalogMaxIntensity)
            ? (magnitude, depth, canceled) {
          return NativeJianConnection.prepare({
            'op': jianEewTypes.contains(type) ? 'eewMaxIntensity' : 'ordinaryCatalogMaxIntensity',
            'source': type,
            'canceled': canceled,
            'magnitude': magnitude,
            'depth': depth,
            'intensity': payload['intensity']?.toString().codeUnits,
            'maxMMI': payload['maxMMI']?.toString().codeUnits,
          }) as Map<String, dynamic>;
        } : null,
        projectCatalogLocation: _nativeEewLocation && jianEewTypes.contains(type)
            ? (lat, lng) => _projectGeographicLocation(type, payload, lat, lng)
            : _nativeOrdinaryEastAsiaLocation &&
            (type == 'cwa' || (type == 'jma' &&
                (payload['telegram'] ?? payload['telegramType']) == 'VXSE53'))
            ? (_, _) => String.fromCharCodes((NativeJianConnection.prepare({
                'op': 'ordinaryEastAsiaLocation',
                'source': type,
                'place': payload['placeName']?.toString().codeUnits,
                'hypocenterUnknown': payload['hypocenterUnknown'] == true,
              }) as List).cast<int>())
            : _nativeOrdinaryGeographicLocation &&
                type != 'jma' && type != 'cwa' && !jianEewTypes.contains(type)
              ? (lat, lng) => _projectGeographicLocation(type, payload, lat, lng)
              : null,
        projectKmaReportedAreas: _nativeKmaReportedAreas && type == 'kma-eew'
            ? (canceled) {
          final input = payload['maxIntensityArea'];
          final result = NativeJianConnection.prepare({
            'op': 'kmaReportedAreas',
            'canceled': canceled,
            'areas': input is List ? [
              for (final item in input) item is String ? item.codeUnits : null,
            ] : null,
          }) as List;
          return List<String>.unmodifiable(
            result.map((units) => String.fromCharCodes((units as List).cast<int>())),
          );
        } : null,
      );
      if (event != null) emitUnified(event);
    } catch (error) {
      lastError = '$type 报文解析失败: $error';
      debugPrint('Jian Project: $lastError');
    }
  }

  Map<String, dynamic> _projectEewSourceFields(String source, Map raw) {
    const clocks = ['originTime', 'reportTime'];
    const values = ['magnitude', 'depth', 'latitude', 'longitude'];
    return NativeJianConnection.prepare({
      'op': 'eewSourceFields',
      'source': source,
      'magnitudeUnknown': raw['magnitudeUnknown'] == true,
      'hypocenterUnknown': raw['hypocenterUnknown'] == true,
      'clockNumbers': {
        for (final key in clocks)
          if (raw[key] is num) key: raw[key],
      },
      'clockTexts': {
        for (final key in clocks)
          if (raw[key] != null && raw[key] is! num)
            key: raw[key].toString().codeUnits,
      },
      'numbers': {
        for (final key in values)
          if (raw[key] case final num value when value.isFinite) key: value,
      },
      'texts': {
        for (final key in values)
          if (raw[key] case final String value) key: value.codeUnits,
      },
    }) as Map<String, dynamic>;
  }

  String _projectGeographicLocation(
    String source, Map raw, double? lat, double? lng,
  ) {
    final request = <String, dynamic>{
      'op': jianEewTypes.contains(source) ? 'eewLocation' : 'ordinaryGeographicLocation',
      'source': source,
      'place': raw['placeName']?.toString().codeUnits,
      'translatedPlace': raw['placename_zh']?.toString().codeUnits,
      'hypocenterUnknown': raw['hypocenterUnknown'] == true,
      'latitude': lat,
      'longitude': lng,
    };
    var result = NativeJianConnection.prepare(request) as Map;
    if (result['needsLookup'] == true) {
      final regions = EpicenterRegionService.instance;
      if (!regions.isLoaded) unawaited(regions.load());
      final ready = regions.nativeLookupReady;
      result = NativeJianConnection.prepare({
        ...request,
        'nativeDetailReady': ready,
        'customDetail': ready ? null : regions.lookup(lat!, lng!)?.codeUnits,
      }) as Map;
    }
    return String.fromCharCodes((result['location'] as List).cast<int>());
  }

  void _requestHistory(int generation) {
    final Duration period;
    final List<String> commands;
    if (_nativeHistoryPlan) {
      final plan = NativeJianConnection.prepare({
        'op': 'historyPlan',
        'alreadyScheduled': _requestedHistory,
      }) as Map?;
      if (plan == null) return;
      period = Duration(milliseconds: plan['periodMs'] as int);
      commands = (plan['commands'] as List).cast<String>();
    } else {
      if (_requestedHistory) return;
      period = const Duration(milliseconds: 500);
      commands = [for (final source in historyTypes) '${source}list'];
    }
    _requestedHistory = true;
    var index = 0;
    _historyTimer = Timer.periodic(period, (timer) {
      final current = _isCurrent(generation);
      final shouldDispatch = _nativeTransportLifecycle
          ? NativeJianConnection.prepare({
              'op': 'transportHistoryTick', 'current': current,
              'index': index, 'count': commands.length,
            }) == true
          : current && index < commands.length;
      if (!shouldDispatch) {
        timer.cancel();
        return;
      }
      try {
        _socket?.sink.add(commands[index++]);
      } catch (error) {
        _failed(generation, '历史请求失败');
      }
    });
  }

  Future<void> _authFailed(int generation, JianAuthException error) async {
    if (!_isCurrent(generation)) return;
    _credentialInfo = SourceCredentialInfo(
      configured: _credentialInfo.configured,
      expiresAt: _credentialInfo.expiresAt,
      errorCode: error.code,
    );
    authStatus = error.retryable
        ? JianAuthStatus.unavailable
        : JianAuthStatus.invalid;
    final token = _refreshToken;
    final bounded =
        token != null && JianAuthRetryPolicy.isTokenRejection(error.code);
    final stoppedGeneration = generation + 1;
    _failed(
      generation,
      error.message,
      cooldown: const Duration(minutes: 5),
      retry: !bounded && error.retryable,
      preserveAuthStatus: true,
      switchEndpoint: const {'network', 'server'}.contains(error.code),
    );
    if (!bounded) return;
    JianAuthRetryState state;
    try {
      state = await _retryPolicy.rejected(token, error.code, _now());
    } catch (_) {
      if (_isCurrent(stoppedGeneration)) {
        authStatus = JianAuthStatus.invalid;
        lastError = const JianAuthException('retry_storage').message;
        _credentialInfo = SourceCredentialInfo(
          configured: true,
          expiresAt: _credentialInfo.expiresAt,
          errorCode: 'retry_storage',
        );
        updateStatus(SourceStatus.error);
      }
      return;
    }
    if (!_isCurrent(stoppedGeneration)) return;
    final code = state.code ?? error.code;
    authStatus = state.blocked
        ? JianAuthStatus.invalid
        : JianAuthStatus.unavailable;
    lastError = JianAuthException(code).message;
    _credentialInfo = SourceCredentialInfo(
      configured: true,
      expiresAt: _credentialInfo.expiresAt,
      errorCode: code,
    );
    updateStatus(SourceStatus.error);
    if (!state.blocked) {
      final delay = state.nextAttemptAt!.difference(_now());
      _retryTimer = Timer(delay.isNegative ? Duration.zero : delay, () {
        if (_isCurrent(stoppedGeneration)) unawaited(_open());
      });
    }
  }

  void _failed(
    int generation,
    String error, {
    Duration? cooldown,
    bool retry = true,
    bool preserveAuthStatus = false,
    bool switchEndpoint = true,
  }) {
    if (!_isCurrent(generation)) return;
    ++_generation;
    lastError = error;
    if (!preserveAuthStatus && authStatus != JianAuthStatus.anonymous) {
      authStatus = JianAuthStatus.unavailable;
      _credentialInfo = SourceCredentialInfo(
        configured: _credentialInfo.configured,
        expiresAt: _credentialInfo.expiresAt,
        errorCode: kIsWeb && _connectedAt == null
            ? 'browser_connection'
            : 'connection',
      );
    }
    debugPrint('Jian Project: $error');
    final plan =
        NativeJianConnection.prepare({
              'op': 'retry',
              'index': _endpointIndex,
              'failures': _failures,
              'stableMillis': _connectedAt == null
                  ? null
                  : _now().difference(_connectedAt!).inMilliseconds,
              'cooldownMs': cooldown?.inMilliseconds,
              'switchEndpoint': retry && switchEndpoint,
            })
            as Map;
    _endpointIndex = plan['index'] as int;
    _failures = plan['failures'] as int;
    final delay = Duration(milliseconds: plan['delayMs'] as int);
    _nextAttemptAt = _now().add(delay);
    unawaited(_saveRetryAfter(_nextAttemptAt!));
    _closeConnection();
    updateStatus(SourceStatus.error);
    NetworkDiagnostic.event("jian_policy", generation, "retry_decision", {
      "error": error,
      "retry": retry,
      "delayMs": delay.inMilliseconds,
      "nextAttemptUtc": _nextAttemptAt?.toUtc().toIso8601String(),
    });
    if (retry) _retryTimer = Timer(delay, () => unawaited(_open()));
  }

  Future<void> _saveRetryAfter(DateTime time) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(retryAfterPreferenceKey, time.millisecondsSinceEpoch);
    } catch (error) {
      debugPrint('Jian Project: 无法保存重连间隔: $error');
    }
  }

  void _closeConnection() {
    _retryTimer?.cancel();
    _heartbeatTimer?.cancel();
    _historyTimer?.cancel();
    final subscription = _subscription;
    _subscription = null;
    final socket = _socket;
    _socket = null;
    if (socket != null)
      _closing.close(() async {
        final closed = socket.sink.close();
        cancelSourceSubscription(subscription);
        await closed;
      });
    _connectedAt = null;
    _lastFrameAt = null;
  }

  @override
  void disconnect() {
    _enabled = false;
    ++_generation;
    _closeConnection();
    authStatus = JianAuthStatus.anonymous;
    updateStatus(SourceStatus.disconnected);
  }

  @override
  void dispose() {
    disconnect();
    _disposed = true;
    _authService.close();
    super.dispose();
  }
}
