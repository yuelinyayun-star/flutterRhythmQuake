import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../models/unified_quake_data.dart';
import 'source_http_client.dart';
import 'wolfx_jma_session_portable.dart'
    if (dart.library.io) 'wolfx_jma_session_io.dart';

/// Wolfx publishes detailed JMA reports over HTTP independently of its socket.
class WolfxJmaDetailFeed {
  WolfxJmaDetailFeed({
    this.onReport,
    http.Client? client,
    DateTime Function()? now,
  }) : _client = client ?? createSourceHttpClient(),
       _ownsClient = client == null,
       _now = now ?? DateTime.now;

  static final _uri = Uri.https('api.wolfx.jp', '/jma_earthquake_detail.json');
  static const refreshInterval = Duration(seconds: 10);

  final void Function(UnifiedQuakeData)? onReport;
  final http.Client _client;
  final bool _ownsClient;
  final DateTime Function() _now;
  DetailSession? _session;
  Timer? _timer;
  String? _etag;
  Future<void>? _request;
  DateTime? _lastSnapshotAt;
  int _generation = 0;

  void start() {
    if (_timer != null) return;
    _session ??= openDetailSession();
    _timer = Timer.periodic(refreshInterval, (_) => unawaited(fetchNow()));
    unawaited(fetchNow());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    _generation++;
  }

  void dispose() {
    stop();
    _session?.close();
    if (_ownsClient) _client.close();
  }

  /// Read a live snapshot or wait for the poll already in progress.
  Future<List<UnifiedQuakeData>>? runningObservationSnapshot() {
    final generation = _generation;
    return switch (_read(manual: false)) {
      DetailRead.join => _request!.then(
        (_) => generation == _generation ? _session!.snapshot() : const [],
      ),
      DetailRead.snapshot => Future.value(_session!.snapshot()),
      DetailRead.unavailable => null,
      DetailRead.fetch => throw StateError('Unexpected live detail request'),
    };
  }

  DetailRead _read({required bool manual}) {
    final at = _lastSnapshotAt;
    final pending = _request != null;
    final running = _timer != null;
    final age = at != null && !pending && (manual || running)
        ? _now().difference(at).inMicroseconds
        : null;
    return detailRead(manual, running, pending, age);
  }

  /// An on-demand map reader uses its own feed without a live report callback.
  Future<List<UnifiedQuakeData>> observedReports() async {
    final generation = _generation;
    switch (_read(manual: true)) {
      case DetailRead.join:
      case DetailRead.fetch:
        await fetchNow();
      case DetailRead.snapshot:
        break;
      case DetailRead.unavailable:
        throw StateError('Unexpected unavailable manual detail snapshot');
    }
    return generation == _generation ? _session!.snapshot() : const [];
  }

  @visibleForTesting
  Future<void> fetchNow() {
    _session ??= openDetailSession();
    return _request ??= _fetch().whenComplete(() {
      _request = null;
    });
  }

  Future<void> _fetch() async {
    final generation = _generation;
    try {
      final response = await _client
          .get(_uri, headers: {if (!kIsWeb) 'If-None-Match': ?_etag})
          .timeout(const Duration(seconds: 8));
      switch (detailResponse(_generation == generation, response.statusCode)) {
        case DetailResponse.stale:
          return;
        case DetailResponse.refresh:
          _lastSnapshotAt = _now();
          return;
        case DetailResponse.error:
          debugPrint('Wolfx JMA detail HTTP ${response.statusCode}');
          return;
        case DetailResponse.decode:
          _session!.receive(
            response.bodyBytes,
            _now,
            onReport,
            () => _generation == generation,
          );
      }
      if (_generation != generation) return;
      _etag = response.headers['etag'];
      _lastSnapshotAt = _now();
    } catch (error) {
      if (_generation == generation) {
        debugPrint('Wolfx JMA detail error: $error');
      }
    }
  }
}
