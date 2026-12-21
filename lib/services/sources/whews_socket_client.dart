import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'api_json_decoder.dart';
import 'source_socket.dart';
import 'source_socket_error.dart';
import 'source_connection_lifecycle.dart';
import 'source_connection_diagnostics.dart';
import '../whews_authorization_policy.dart';
import '../native_whews_connection.dart';

enum WhewsSocketState {
  disconnected,
  connecting,
  connected,
  unauthorized,
  error,
}

class WhewsSocketClient {
  WhewsSocketClient({
    required this.url,
    String apiToken = '',
    required this.onMessage,
    this.onStateChanged,
    this.frameDecoder = decodeApiJson,
    this.binaryFrameDecoder = decodeApiJsonBytes,
    DateTime Function()? now,
    WebSocketChannel Function(Uri)? socketFactory,
    WhewsAuthorizationPolicy? authorizationPolicy,
    this.rustAnonymousLifecycle = false,
    this.nativeAnonymousBatch,
    this.nativeAnonymousOrdinary,
    List<String>? loopbackEndpointsForTest,
  }) : _loopbackEndpointsForTest = _checkedLoopbackEndpoints(
         url,
         loopbackEndpointsForTest,
       ),
       _apiToken = apiToken.trim(),
       _now = now ?? DateTime.now,
       _authorizationPolicy = authorizationPolicy ?? WhewsAuthorizationPolicy(),
       _socketFactory =
           socketFactory ??
           ((uri) => connectSourceSocket(
             uri,
             connectTimeout: const Duration(seconds: 12),
           ));

  // A single supported anonymous-loopback host can select the entire native
  // connection bundle. This is not a production-domain enablement.
  static const nativeLoopbackOwner = bool.fromEnvironment(
    'RQ_NATIVE_WHEWS_LOOPBACK_OWNER',
  );
  static const nativeHeartbeatExperiment =
      bool.fromEnvironment('RQ_NATIVE_WHEWS_LOOPBACK_HEARTBEAT_POLICY') ||
      nativeLoopbackOwner;

  @visibleForTesting
  bool get usesNativeHeartbeatForTest => _usesNativeHeartbeat;

  // Only the aggregate service enables this for its formal Windows route.
  // An authenticated start keeps its old lifecycle/authorization contract.
  final bool rustAnonymousLifecycle;
  final void Function(List<dynamic>)? nativeAnonymousBatch;
  final void Function(Map<dynamic, dynamic>)? nativeAnonymousOrdinary;
  bool get _nativeAnonymousEnvelope => _apiToken.isEmpty &&
      nativeAnonymousBatch != null && nativeAnonymousOrdinary != null;

  bool get _formalAnonymousRust =>
      rustAnonymousLifecycle && _apiToken.isEmpty;

  static const nativeLifecycleExperiment =
      bool.fromEnvironment('RQ_NATIVE_WHEWS_LOOPBACK_LIFECYCLE') ||
      nativeLoopbackOwner;

  @visibleForTesting
  bool get usesNativeLifecycleForTest =>
      _formalAnonymousRust ||
      (nativeLifecycleExperiment && _isNativeAnonymousLoopback);

  static const nativeRetryDeadlineExperiment =
      bool.fromEnvironment('RQ_NATIVE_WHEWS_LOOPBACK_RETRY_DEADLINE') ||
      nativeLoopbackOwner;

  @visibleForTesting
  bool get usesNativeRetryDeadlineForTest =>
      _formalAnonymousRust ||
      (nativeRetryDeadlineExperiment && usesNativeLifecycleForTest);

  static const nativeConnectionClocksExperiment =
      bool.fromEnvironment('RQ_NATIVE_WHEWS_LOOPBACK_CONNECTION_CLOCKS') ||
      nativeLoopbackOwner;

  @visibleForTesting
  bool get usesNativeConnectionClocksForTest =>
      _formalAnonymousRust ||
      (nativeConnectionClocksExperiment && usesNativeRetryDeadlineForTest);

  bool get _usesNativeHeartbeat =>
      nativeHeartbeatExperiment && _isNativeAnonymousLoopback;

  bool get _isNativeAnonymousLoopback {
    if (_apiToken.isNotEmpty || !NativeWhewsConnection.supported) {
      return false;
    }
    return _isAnonymousLoopbackUrl(activeUrl);
  }

  static bool _isAnonymousLoopbackUrl(String url) {
    final uri = Uri.tryParse(url);
    return uri != null &&
        uri.scheme == 'ws' &&
        uri.host == '127.0.0.1' &&
        uri.hasPort &&
        uri.port > 0 &&
        uri.path == '/ws/all' &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment;
  }

  static List<String>? _checkedLoopbackEndpoints(
    String url,
    List<String>? endpoints,
  ) {
    if (endpoints == null) return null;
    if (endpoints.isEmpty ||
        endpoints.first != url ||
        !endpoints.every(_isAnonymousLoopbackUrl)) {
      throw ArgumentError('WHEWS test endpoint list must be numeric loopback');
    }
    return List.unmodifiable(endpoints);
  }

  bool _heartbeatDeadline(
    String kind,
    Duration elapsed,
    Duration legacyThreshold,
    String action,
  ) {
    if (!_usesNativeHeartbeat && !usesNativeConnectionClocksForTest) {
      return elapsed > legacyThreshold;
    }
    return NativeWhewsConnection.prepare({
          'op': 'heartbeat_deadline',
          'kind': kind,
          'elapsedUs': elapsed.inMicroseconds,
        }) ==
        action;
  }

  static const heartbeatInterval = Duration(seconds: 30);
  static const stallTimeout = Duration(seconds: 90);
  static const livenessTimeout = Duration(seconds: 20);
  final String url;
  final List<String>? _loopbackEndpointsForTest;
  late final List<String> _urls =
      _loopbackEndpointsForTest ??
      List<String>.from(
        NativeWhewsConnection.prepare({'op': 'endpoints', 'url': url}) as List,
      );
  int _endpointIndex = 0;
  int _defaultEndpointIndex = 0;
  String get activeUrl => _urls[_endpointIndex];
  final void Function(dynamic) onMessage;
  final void Function(WhewsSocketState)? onStateChanged;
  final DateTime Function() _now;
  final WebSocketChannel Function(Uri) _socketFactory;
  final WhewsAuthorizationPolicy _authorizationPolicy;
  dynamic Function(String) frameDecoder;
  dynamic Function(List<int>) binaryFrameDecoder;
  static final Map<String, SourceConnectionBarrier> _closeBarriers = {};
  SourceConnectionBarrier get _closing =>
      _closeBarriers.putIfAbsent(url, SourceConnectionBarrier.new);
  final _watchdog = SourceActivityWatchdog(heartbeatInterval);
  String _apiToken;
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _reconnectTimer, _heartbeatTimer, _livenessTimer, _stableTimer;
  NativeWhewsDeadline? _nativeRetryDeadline;
  final _clocks = <String, NativeWhewsDeadline>{};
  Map<String, dynamic>? _nativeWatchdog;

  void _cancelClock(String key) => _clocks.remove(key)?.cancel();

  void _scheduleClock(
    String key,
    int seconds,
    int serial,
    void Function() fire, {
    bool periodic = false,
  }) {
    _cancelClock(key);
    late final NativeWhewsDeadline deadline;
    deadline = NativeWhewsDeadline(seconds, serial, (generation) {
      if (!identical(_clocks[key], deadline)) return;
      if (!periodic) _cancelClock(key);
      if (_running && generation == _serial) fire();
    }, periodic: periodic);
    _clocks[key] = deadline;
  }

  Future<void> _waitNativeReady(Future<void> ready, int serial) {
    final result = Completer<void>();
    final deadline = DateTime.now().add(const Duration(seconds: 12));
    void finish([Object? error, StackTrace? stack]) {
      if (result.isCompleted) return;
      _cancelClock('ready');
      _finishReady = null;
      if (error == null) {
        result.complete();
      } else {
        result.completeError(error, stack);
      }
    }

    _finishReady = finish;
    ready.then(
      (_) => finish(),
      onError: (Object e, StackTrace st) {
        finish(e, st);
      },
    );
    _scheduleClock('ready', 12, serial, () {
      if (_heartbeatDeadline(
        'liveness',
        DateTime.now().difference(deadline),
        const Duration(seconds: 5),
        'rearm',
      )) {
        _scheduleClock(
          'ready',
          2,
          serial,
          () => finish(
            TimeoutException(
              'Future not completed',
              const Duration(seconds: 2),
            ),
          ),
        );
      } else {
        finish(
          TimeoutException(
            'Source handshake timed out',
            const Duration(seconds: 12),
          ),
        );
      }
    });
    return result.future;
  }

  void Function()? _finishReady;

  void _cancelRetryDeadline() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _nativeRetryDeadline?.cancel();
    _nativeRetryDeadline = null;
  }

  int _legacySerial = 0, _legacyRetrySeconds = 3;
  bool _legacyRunning = false;
  bool _authorizationRejected = false, _aliveConfirmed = false;
  Map<String, dynamic>? _nativeLifecycle;

  int get _serial => _nativeLifecycle?['generation'] as int? ?? _legacySerial;
  int get _retrySeconds =>
      _nativeLifecycle?['seconds'] as int? ?? _legacyRetrySeconds;
  bool get _running => _nativeLifecycle?['running'] as bool? ?? _legacyRunning;

  Map<String, dynamic> _transition(String event, {int code = 0}) =>
      _nativeLifecycle = Map<String, dynamic>.from(
        NativeWhewsConnection.prepare({
          'op': 'lifecycle',
          'event': event,
          'generation': _serial,
          'seconds': _retrySeconds,
          'running': _running,
          'code': code,
          'index': _endpointIndex,
          'count': _urls.length,
        }) as Map,
      );

  int _advanceGeneration() {
    if (_nativeLifecycle == null) return ++_legacySerial;
    _transition('advance');
    return _serial;
  }

  void _markStable() {
    if (_nativeLifecycle == null) {
      _legacyRetrySeconds = 3;
    } else {
      _transition('stable');
    }
  }

  DateTime? _lastFrameAt;
  bool get isRunning => _running;
  bool get authorizationRejected => _authorizationRejected;
  bool get aliveConfirmed => _aliveConfirmed;
  Future<void> get closed => _closing.wait();

  void _diagnostic(String event, [Map<String, Object?> fields = const {}]) {
    final uri = Uri.tryParse(activeUrl);
    recordSourceConnection({
      'source': 'WHEWS',
      'endpoint': uri == null
          ? 'invalid'
          : '${uri.scheme}://${uri.host}${uri.path}',
      'event': event,
      'serial': _serial,
      ...fields,
    }, secret: _apiToken);
  }

  void reconnect() {
    if (!_running || _authorizationRejected || _channel == null) return;
    _handleClosed(_channel!, _serial, trigger: 'requested_reconnect');
  }

  void setApiToken(String token) {
    final next = token.trim();
    if (next == _apiToken) return;
    final restart = _running;
    stop();
    _apiToken = next;
    _authorizationRejected = false;
    if (restart && next.isNotEmpty) start();
  }

  void setDefaultServerIndex(int index) {
    if (index < 0 || index >= _urls.length) return;
    final changed = _defaultEndpointIndex != index || _endpointIndex != index;
    _defaultEndpointIndex = index;
    if (!changed || _authorizationRejected) return;
    final restart = _running;
    if (restart) stop();
    _endpointIndex = index;
    if (restart) start();
  }

  void validateNativeHost() {
    if (_nativeAnonymousEnvelope) requireWhewsEnvelopeAbi();
    if (_formalAnonymousRust) {
      NativeWhewsConnection.requireFeature('lifecycle');
      NativeWhewsConnection.requireFeature('nativeDeadline');
      NativeWhewsConnection.requireFeature('heartbeatPolicy');
      NativeWhewsConnection.requireFeature('periodicDeadline');
      return;
    }
    if (!nativeLifecycleExperiment &&
        !nativeRetryDeadlineExperiment &&
        !nativeConnectionClocksExperiment &&
        !nativeHeartbeatExperiment) {
      return;
    }
    if (_apiToken.isNotEmpty || !_isAnonymousLoopbackUrl(url)) return;
    if ((nativeConnectionClocksExperiment &&
            (!nativeRetryDeadlineExperiment || !nativeLifecycleExperiment)) ||
        (nativeRetryDeadlineExperiment && !nativeLifecycleExperiment)) {
      throw StateError('WHEWS native deadlines require the native lifecycle');
    }
    if (nativeHeartbeatExperiment || nativeConnectionClocksExperiment) {
      NativeWhewsConnection.requireFeature('heartbeatPolicy');
    }
    if (nativeLifecycleExperiment) {
      NativeWhewsConnection.requireFeature('lifecycle');
    }
    if (nativeRetryDeadlineExperiment) {
      NativeWhewsConnection.requireFeature('nativeDeadline');
    }
    if (nativeConnectionClocksExperiment) {
      NativeWhewsConnection.requireFeature('periodicDeadline');
    }
  }

  void start() {
    if (_running) return;
    validateNativeHost();
    if (usesNativeLifecycleForTest) {
      _transition('start');
    } else {
      _legacyRunning = true;
      _legacyRetrySeconds = 3;
    }
    _authorizationRejected = false;
    _endpointIndex = _defaultEndpointIndex;
    unawaited(_connect());
  }

  Future<void> _connect() async {
    if (!_running || _authorizationRejected || _channel != null) return;
    final serial = _advanceGeneration();
    _cancelRetryDeadline();
    var blockedCause = 'previous_close_unconfirmed';
    try {
      await _closing.wait();
      if (!_running || serial != _serial) return;
      blockedCause = 'retry_state_unavailable';
      final blocked = _apiToken.isEmpty
          ? null
          : await _authorizationPolicy.blockedCode(activeUrl, _apiToken);
      if (!_running || serial != _serial) return;
      if (blocked != null) {
        _authorizationRejected = true;
        _diagnostic('start_blocked', {
          'cause': 'previous_rejection',
          'code': blocked,
        });
        onStateChanged?.call(
          blocked == 4401 || blocked == 401
              ? WhewsSocketState.unauthorized
              : WhewsSocketState.error,
        );
        return;
      }
    } catch (error) {
      if (_running && serial == _serial) {
        _diagnostic('start_blocked', {
          'cause': blockedCause,
          'error': error.toString(),
        });
        _authorizationRejected = true;
        onStateChanged?.call(WhewsSocketState.error);
      }
      return;
    }
    if (!_running || _authorizationRejected || serial != _serial) return;
    _stopHeartbeatTimers();
    _aliveConfirmed = false;
    _lastFrameAt = null;
    onStateChanged?.call(WhewsSocketState.connecting);
    _diagnostic('connect');
    WebSocketChannel? channel;
    try {
      channel = _socketFactory(buildConnectionUri(activeUrl, _apiToken));
      _channel = channel;
      _subscription = channel.stream.listen(
        (frame) => _handleFrame(channel!, serial, frame),
        onError: (Object error, StackTrace stack) {
          if (_isCurrent(channel!, serial))
            _handleClosed(
              channel,
              serial,
              code: sourceSocketStatusCode(error),
              trigger: 'transport_error',
              error: error,
            );
        },
        onDone: () => _handleClosed(channel!, serial),
        cancelOnError: true,
      );
      if (usesNativeConnectionClocksForTest) {
        await _waitNativeReady(channel.ready, serial);
      } else {
        await sourceReady(channel.ready, const Duration(seconds: 12));
      }
      if (!_isCurrent(channel, serial)) return;
      _startHeartbeat(channel, serial);
    } catch (error) {
      if (serial != _serial || !_running) return;
      if (channel == null) {
        _diagnostic('connect_error', {
          'error': error.toString(),
          'httpStatus': sourceSocketStatusCode(error),
        });
        _scheduleRetry(serial);
        return;
      }
      if (_isCurrent(channel, serial))
        _handleClosed(
          channel,
          serial,
          code: sourceSocketStatusCode(error),
          trigger: 'ready_error',
          error: error,
        );
    }
  }

  void _handleFrame(WebSocketChannel channel, int serial, dynamic raw) {
    if (!_isCurrent(channel, serial)) return;
    dynamic decoded;
    int? nativeKind;
    try {
      if (_nativeAnonymousEnvelope && (raw is String || raw is List<int>)) {
        final envelope = decodeWhewsSocketFrame(raw as Object);
        decoded = envelope.body;
        nativeKind = envelope.kind;
      } else {
        decoded = raw is String
            ? frameDecoder(raw)
            : raw is List<int>
            ? binaryFrameDecoder(raw)
            : raw;
      }
    } catch (_) {
      return;
    }
    if (decoded is Map &&
        (decoded['ok'] == false ||
            const {
              'error',
              'auth_error',
              'auth_fail',
            }.contains(decoded['type']))) {
      final code = decoded['code'] is num
          ? (decoded['code'] as num).toInt()
          : null;
      _diagnostic('server_error', {
        'type': decoded['type']?.toString(),
        'code': decoded['code'],
        'message': decoded['message']?.toString(),
        'error': decoded['error']?.toString(),
        'detail': decoded['detail']?.toString(),
      });
      // Unknown server rejection is also terminal, never a proof of liveness.
      _handleClosed(
        channel,
        serial,
        trigger: 'server_error_frame',
        code: code == 4503
            ? 4503
            : const {401, 403, 429, 4401, 4403, 4008}.contains(code)
            ? code
            : 4403,
      );
      return;
    }
    if (nativeKind == 0 ||
        (nativeKind == null && decoded is! Map && decoded is! List)) {
      return;
    }
    _lastFrameAt = _now();
    if (!_aliveConfirmed) {
      _aliveConfirmed = true;
      _diagnostic('alive_confirmed');
      _livenessTimer?.cancel();
      _cancelClock('liveness');
      onStateChanged?.call(WhewsSocketState.connected);
      void stable() {
        if (_isCurrent(channel, serial) && _aliveConfirmed) _markStable();
      }

      if (usesNativeConnectionClocksForTest) {
        _scheduleClock('stable', 60, serial, stable);
      } else {
        _stableTimer = Timer(const Duration(minutes: 1), stable);
      }
    }
    if (nativeKind == 3 ||
        (nativeKind == null && decoded is Map && decoded['type'] == 'heartbeat')) {
      try {
        channel.sink.add(jsonEncode({'type': 'ping'}));
      } catch (error) {
        _handleClosed(
          channel,
          serial,
          trigger: 'ping_send_error',
          error: error,
        );
      }
      return;
    }
    if (nativeKind == 4 ||
        (nativeKind == null && decoded is Map && decoded['type'] == 'pong')) {
      return;
    }
    if (nativeKind == 2) {
      nativeAnonymousBatch!(decoded as List<dynamic>);
    } else if (nativeKind == 1) {
      nativeAnonymousOrdinary!(decoded as Map<dynamic, dynamic>);
    } else {
      onMessage(decoded);
    }
  }

  void _startHeartbeat(WebSocketChannel channel, int serial) {
    final nativeClocks = usesNativeConnectionClocksForTest;
    if (nativeClocks) {
      _nativeWatchdog = {'previousUs': _now().microsecondsSinceEpoch};
    } else {
      _watchdog.reset(_now());
    }
    void probe() {
      try {
        channel.sink.add(jsonEncode({'type': 'ping'}));
      } catch (error) {
        _handleClosed(
          channel,
          serial,
          trigger: 'ping_send_error',
          error: error,
        );
      }
    }

    probe();
    if (!_isCurrent(channel, serial)) return;
    void armLiveness() {
      final deadline = _now().add(livenessTimeout);
      void expire() {
        if (!_isCurrent(channel, serial) || _aliveConfirmed) return;
        if (_heartbeatDeadline(
          'liveness',
          _now().difference(deadline),
          const Duration(seconds: 5),
          'rearm',
        )) {
          armLiveness();
          return;
        }
        _handleClosed(channel, serial, trigger: 'liveness_timeout');
      }

      if (nativeClocks) {
        _scheduleClock('liveness', 20, serial, expire);
      } else {
        _livenessTimer = Timer(livenessTimeout, expire);
      }
    }

    if (!_aliveConfirmed) armLiveness();
    void heartbeat() {
      if (!_isCurrent(channel, serial)) return;
      final bool mayExpire;
      if (nativeClocks) {
        _nativeWatchdog = Map<String, dynamic>.from(
          NativeWhewsConnection.prepare({
            ...?_nativeWatchdog,
            'op': 'heartbeat_watch',
            'nowUs': _now().microsecondsSinceEpoch,
          }) as Map,
        );
        mayExpire = _nativeWatchdog!['mayExpire'] as bool;
      } else {
        mayExpire = _watchdog.mayDeclareStale(_now());
      }
      if (mayExpire &&
          _lastFrameAt != null &&
          _heartbeatDeadline(
            'stall',
            _now().difference(_lastFrameAt!),
            stallTimeout,
            'close',
          )) {
        _handleClosed(channel, serial, trigger: 'heartbeat_stale');
        return;
      }
      probe();
    }

    if (nativeClocks) {
      _scheduleClock('heartbeat', 30, serial, heartbeat, periodic: true);
    } else {
      _heartbeatTimer = Timer.periodic(heartbeatInterval, (_) => heartbeat());
    }
  }

  void _stopHeartbeatTimers() {
    _finishReady?.call();
    for (final key in _clocks.keys.toList()) {
      _cancelClock(key);
    }
    _nativeWatchdog = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _livenessTimer?.cancel();
    _livenessTimer = null;
    _stableTimer?.cancel();
    _stableTimer = null;
  }

  void _handleClosed(
    WebSocketChannel channel,
    int serial, {
    int? code,
    String trigger = 'peer_close',
    Object? error,
  }) {
    if (!_isCurrent(channel, serial)) return;
    final closeCode = code ?? channel.closeCode;
    _diagnostic('disconnected', {
      'trigger': trigger,
      'code': closeCode,
      'peerCloseCode': channel.closeCode,
      'peerCloseReason': channel.closeReason,
      if (error != null) 'error': error.toString(),
    });
    _advanceGeneration();
    _stopHeartbeatTimers();
    final subscription = _subscription;
    _subscription = null;
    _channel = null;
    _aliveConfirmed = false;
    _lastFrameAt = null;
    _closing.close(() async {
      final closed = channel.sink.close();
      cancelSourceSubscription(subscription);
      await closed;
    });
    if (!_running) return;
    if (WhewsAuthorizationPolicy.isTerminal(closeCode)) {
      _authorizationRejected = true;
      final rejectedUrl = activeUrl;
      final rejectedToken = _apiToken;
      if (rejectedToken.isNotEmpty) {
        _closing.close(
          () => _authorizationPolicy.block(
            rejectedUrl,
            rejectedToken,
            closeCode!,
          ),
        );
      }
      _diagnostic('retry_stopped', {'code': closeCode});
      _cancelRetryDeadline();
      onStateChanged?.call(
        closeCode == 4401 || closeCode == 401
            ? WhewsSocketState.unauthorized
            : WhewsSocketState.error,
      );
      return;
    }
    _scheduleRetry(_serial, temporaryAuthFailure: closeCode == 4503);
  }

  void _scheduleRetry(int serial, {bool temporaryAuthFailure = false}) {
    if (!_running || _authorizationRejected) return;
    onStateChanged?.call(WhewsSocketState.error);
    final previousUrl = activeUrl;
    final code = temporaryAuthFailure ? 4503 : 0;
    final int delay;
    if (_nativeLifecycle != null) {
      final plan = _transition('retry', code: code);
      delay = plan['delay'] as int;
      _endpointIndex = plan['index'] as int;
    } else {
      final plan = NativeWhewsConnection.prepare({
        'op': 'retry',
        'index': _endpointIndex,
        'count': _urls.length,
        'seconds': _retrySeconds,
        'code': code,
      }) as Map;
      delay = plan['delay'] as int;
      _endpointIndex = plan['index'] as int;
      _legacyRetrySeconds = plan['next'] as int;
    }
    if (previousUrl != activeUrl) {
      _diagnostic('endpoint_switched', {
        'previousEndpoint': WhewsAuthorizationPolicy.endpoint(previousUrl),
      });
    }
    _diagnostic('retry_scheduled', {'afterSeconds': delay});
    _cancelRetryDeadline();
    void fire(int generation) {
      if (_running && generation == _serial && !_authorizationRejected) {
        unawaited(_connect());
      }
    }

    if (_nativeLifecycle != null && usesNativeRetryDeadlineForTest) {
      late final NativeWhewsDeadline deadline;
      deadline = NativeWhewsDeadline(delay, serial, (generation) {
        if (!identical(_nativeRetryDeadline, deadline)) return;
        _cancelRetryDeadline();
        fire(generation);
      });
      _nativeRetryDeadline = deadline;
    } else {
      _reconnectTimer = Timer(Duration(seconds: delay), () => fire(serial));
    }
  }

  bool _isCurrent(WebSocketChannel channel, int serial) =>
      _running && serial == _serial && identical(channel, _channel);
  @visibleForTesting
  static Uri buildConnectionUri(String url, String token) {
    final uri = Uri.parse(url);
    final credential = token.trim();
    if (credential.isEmpty && !uri.queryParameters.containsKey('token')) {
      return uri;
    }
    final parameters = Map<String, String>.of(uri.queryParameters)
      ..remove('token');
    if (credential.isNotEmpty) parameters['token'] = credential;
    return uri.replace(queryParameters: parameters);
  }

  void stop() {
    if (_running || _channel != null) _diagnostic('stop_requested');
    if (_nativeLifecycle != null) {
      _transition('stop');
      _legacySerial = _serial;
      _legacyRetrySeconds = _retrySeconds;
      _nativeLifecycle = null;
    } else {
      ++_legacySerial;
    }
    _legacyRunning = false;
    _cancelRetryDeadline();
    _stopHeartbeatTimers();
    final channel = _channel;
    final subscription = _subscription;
    _channel = null;
    _subscription = null;
    if (channel != null)
      _closing.close(() async {
        final closed = channel.sink.close();
        cancelSourceSubscription(subscription);
        await closed;
      });
    _lastFrameAt = null;
    _aliveConfirmed = false;
    onStateChanged?.call(WhewsSocketState.disconnected);
  }

  void dispose() => stop();
}
