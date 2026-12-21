import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import 'native_weather_playback_catalog.dart'
    if (dart.library.js_interop) 'native_weather_playback_media_web.dart';
import 'native_weather_playback_scheduler.dart';
import 'sources/source_http_client.dart';
import 'sources/web_source_proxy.dart';
import 'sources/fan_radar_service.dart';
import 'sources/jma_radar_service.dart';
import 'sources/jma_satellite_cloud_service.dart';
import 'sources/nsmc_satellite_cloud_service.dart';

class WeatherPlaybackFrame {
  const WeatherPlaybackFrame(this.source, this.time, this.data);
  final String source;
  final DateTime time;
  final Object data;
}

/// A display session only: no live service writes and no background subscriptions.
/// Retains at most three compressed images / 16 MiB; never caches decoded pixels.
///
/// Playback scheduling state and admission decisions are owned by Rust
/// (`NativeWeatherPlaybackScheduler`); Flutter executes only timers, HTTP I/O,
/// PNG/tile decoding, and UI projection.
class WeatherPlaybackController extends ChangeNotifier {
  WeatherPlaybackController({
    http.Client? client,
    this.interval = const Duration(milliseconds: 1000),
    this.autoPrepare = true,
    @visibleForTesting
    NativeWeatherPlaybackScheduler Function()? schedulerFactory,
  }) : _client = client ?? createSourceHttpClient() {
    final open = schedulerFactory ?? NativeWeatherPlaybackScheduler.new;
    try {
      final scheduler = open();
      try {
        if (scheduler.send(const {'op': 'mediaAbi'})['version'] != 1) {
          throw StateError('Rust weather playback media ABI v1 unavailable');
        }
        _scheduler = scheduler;
      } catch (_) {
        scheduler.close();
        rethrow;
      }
    } catch (error) {
      _scheduler = null;
      _unavailableReason = '实况回放不可用：$error';
    }
  }

  static const sources = <String, int>{
    'radarChinaLayer': 0,
    'precipitationChinaLayer': 1,
    'jmaRadarLayer': 2,
    'jmaSatelliteCloudLayer': 3,
    'nsmcSatelliteCloudLayer': 4,
  };
  NativeWeatherPlaybackScheduler? _scheduler;
  String? _unavailableReason;
  bool _disposed = false;
  final http.Client _client;
  final Duration interval;
  final bool autoPrepare;
  final frame = ValueNotifier<WeatherPlaybackFrame?>(null);
  final _images = <int, Uint8List>{};
  List<Map<String, dynamic>> entries = const [];
  Completer<void>? _cloudReady;
  Timer? _timer;

  bool get schedulerAvailable => _scheduler != null;
  String? get unavailableReason => _unavailableReason;
  String? get source => _scheduler?.source;
  String? get error => _unavailableReason ?? _scheduler?.error;
  int get index => _scheduler?.index ?? 0;
  bool get loading => _scheduler?.loading ?? false;
  bool get playing => _scheduler?.playing ?? false;
  bool get isDisposed => _disposed || (_scheduler?.disposed ?? false);
  bool get supported => _scheduler?.supported ?? false;
  int get cachedBytes => _images.values.fold(0, (sum, b) => sum + b.length);

  DateTime timeAt(int value) => DateTime.fromMillisecondsSinceEpoch(
    entries[value]['epochMs'] as int,
    isUtc: true,
  );

  void _releaseCloudWait() {
    final ready = _cloudReady;
    _cloudReady = null;
    if (ready != null && !ready.isCompleted) ready.complete();
  }

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _applyActions(Map<String, dynamic> response) {
    final actions = response['actions'];
    if (actions is! List) return;
    for (final raw in actions) {
      if (raw is! Map) continue;
      switch (raw['type']) {
        case 'releaseCloudWait':
          _releaseCloudWait();
        case 'cancelTimer':
          _cancelTimer();
        case 'clearEntries':
          entries = const [];
        case 'clearImages':
          _images.clear();
        case 'clearFrame':
          frame.value = null;
        case 'notify':
          if (!isDisposed) notifyListeners();
        case 'triggerLoad':
          unawaited(load());
        case 'runQueuedShow':
          final queued = (raw['value'] as num?)?.toInt();
          if (queued != null) unawaited(show(queued));
        case 'scheduleTimer':
          _timer = Timer(interval, _onTick);
      }
    }
  }

  Future<void> _onTick() async {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    final res = scheduler.send(const {'op': 'tick'});
    _applyActions(res);
    if (res['decision'] != 'show') return;
    final nextIndex = (res['nextIndex'] as num).toInt();
    await show(nextIndex);
    _schedule();
  }

  void selectSource(String? key) {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    final res = scheduler.send({
      'op': 'selectSource',
      'key': key,
      'autoPrepare': autoPrepare,
    });
    _applyActions(res);
  }

  Future<Uint8List> _get(String url) async {
    final scheduler = _scheduler!;
    final plan = scheduler.send({'op': 'httpPlan', 'url': url});
    final response = await _client
        .get(
          sourceUri(Uri.parse(url)),
          headers: sourceHeaders({
            'User-Agent': 'Mozilla/5.0',
            'Referer': plan['referer'] as String,
          }),
        )
        .timeout(Duration(seconds: plan['timeoutSeconds'] as int));
    // Old callers observed HTTP errors before touching body bytes.
    final status = scheduler.send({'op': 'httpResult', 'status': response.statusCode});
    if (status['httpError'] case final String error) throw StateError(error);
    final bytes = response.bodyBytes;
    final checked = scheduler.send({'op': 'httpResult', 'length': bytes.length});
    if (checked['formatError'] case final String error) throw FormatException(error);
    return bytes;
  }

  bool _isCatalogGenerationCurrent(int generation) {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return false;
    return scheduler.send({
          'op': 'checkCatalogGeneration',
          'generation': generation,
        })['accepted'] ==
        true;
  }

  Future<Uint8List?> _loadCatalog(int kind, int generation) async {
    final scheduler = _scheduler!;
    final url = scheduler.send({'op': 'catalogRequest', 'kind': kind})['url'] as String;
    try {
      return await _get(url);
    } on http.ClientException catch (error) {
      final retry = scheduler.send({
        'op': 'catalogRetry', 'kind': kind, 'generation': generation,
        'message': error.message,
      });
      if (retry['recognized'] != true) rethrow;
      final delay = retry['delayMs'] as int;
      if (delay == 0) return null;
      await Future<void>.delayed(Duration(milliseconds: delay));
      if (!_isCatalogGenerationCurrent(generation)) return null;
      return await _get(url);
    }
  }

  Future<void> load({bool preload = true}) async {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    final begin = scheduler.send({'op': 'beginLoad', 'preload': preload});
    _applyActions(begin);
    if (begin['accepted'] != true) return;
    final generation = (begin['generation'] as num).toInt();
    final kind = (begin['kind'] as num).toInt();
    try {
      final bytes = await _loadCatalog(kind, generation);
      if (bytes == null || !_isCatalogGenerationCurrent(generation)) return;
      final parsed = NativeWeatherPlaybackCatalog.parse(kind, bytes);
      final loaded = scheduler.send({
        'op': 'catalogLoaded',
        'generation': generation,
        'entryCount': parsed.length,
        'preload': preload,
      });
      _applyActions(loaded);
      if (loaded['accepted'] != true) return;
      entries = parsed;
      final warmIndices = (loaded['warmIndices'] as List?) ?? const [];
      for (final rawIndex in warmIndices) {
        await _warm((rawIndex as num).toInt(), generation);
        if (!_isCatalogGenerationCurrent(generation)) return;
      }
      final done = scheduler.send({
        'op': 'loadFinished',
        'generation': generation,
        'error': null,
      });
      _applyActions(done);
    } catch (e) {
      final done = scheduler.send({
        'op': 'loadFinished',
        'generation': generation,
        'error': '$e',
      });
      _applyActions(done);
    }
  }

  Future<void> _warm(int value, int generation) async {
    final scheduler = _scheduler;
    if (scheduler == null ||
        _disposed ||
        _images.containsKey(value) ||
        value >= entries.length) {
      return;
    }
    final pre = scheduler.send({
      'op': 'acceptWarmFrame',
      'generation': generation,
      'index': value,
    });
    if (pre['accepted'] != true) return;
    final url = entries[value]['url'];
    if (url is! String) return;
    final bytes = await _get(url);
    _pngDimensions(bytes);
    final post = scheduler.send({
      'op': 'acceptWarmFrame',
      'generation': generation,
      'index': value,
    });
    if (post['accepted'] != true) return;
    _cacheImage(value, bytes, generation);
  }

  bool _isShowCurrent(int generation, int request) {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return false;
    return scheduler.send({
          'op': 'checkShowCurrent',
          'generation': generation,
          'request': request,
        })['accepted'] ==
        true;
  }

  Future<void> show(int value) async {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    final begin = scheduler.send({'op': 'beginShow', 'value': value});
    _applyActions(begin);
    if (begin['decision'] != 'run') return;

    final generation = (begin['generation'] as num).toInt();
    final request = (begin['request'] as num).toInt();
    final next = (begin['index'] as num).toInt();
    final key = begin['source'] as String;
    final kind = begin['kind'] as int;
    final entry = entries[next];
    final time = timeAt(next);
    String? failure;

    try {
      Object data;
      if (kind == 2) {
        data = JmaRadarFrame(
          basetime: entry['basetime'],
          validtime: entry['validtime'],
          time: time,
        );
      } else if (kind == 3) {
        data = JmaSatelliteCloudFrame(
          basetime: entry['basetime'],
          validtime: entry['validtime'],
          time: time,
        );
      } else if (kind == 4) {
        final ready = Completer<void>();
        _cloudReady = ready;
        data = NsmcSatelliteCloudFrame.tiles(
          time: time,
          onVisibleReady: () {
            if (!ready.isCompleted) ready.complete();
          },
        );
      } else {
        var bytes = _images[next];
        if (bytes == null) bytes = await _get(entry['url'] as String);
        if (!_isShowCurrent(generation, request)) return;
        final (width, height) = _pngDimensions(bytes);
        if (!_cacheImage(next, bytes, generation, request)) return;
        final bounds = scheduler.send(const {'op': 'framePlan'})['bounds'] as List;
        data = FanRadarFrame(
          time: time,
          southWest: LatLng((bounds[0] as num).toDouble(), (bounds[1] as num).toDouble()),
          northEast: LatLng((bounds[2] as num).toDouble(), (bounds[3] as num).toDouble()),
          width: width, height: height, imageBytes: bytes,
        );
      }

      final commit = scheduler.send({
        'op': 'commitShowFrame',
        'generation': generation,
        'request': request,
        'index': next,
      });
      _applyActions(commit);
      if (commit['accepted'] != true) return;
      frame.value = WeatherPlaybackFrame(key, time, data);
      if (commit['waitCloudReady'] == true) {
        final ready = _cloudReady;
        if (ready != null) {
          await ready.future.timeout(Duration(seconds: commit['cloudWaitSeconds'] as int));
        }
      }
    } catch (e) {
      failure = '$e';
    } finally {
      final finish = scheduler.send({
        'op': 'finishShow',
        'generation': generation,
        'request': request,
        'error': failure,
      });
      _applyActions(finish);
    }
  }

  (int, int) _pngDimensions(Uint8List bytes) {
    final result = _scheduler!.send({
      'op': 'decodePngHeader',
      'length': bytes.length,
      'header': bytes.length >= 24 ? Uint8List.sublistView(bytes, 0, 24) : bytes,
    });
    if (result['formatError'] case final String error) throw FormatException(error);
    return (result['width'] as int, result['height'] as int);
  }

  bool _cacheImage(int index, Uint8List bytes, int generation, [int? request]) {
    final result = _scheduler!.send({
      'op': 'cacheInsert', 'index': index, 'length': bytes.length,
      'generation': generation, 'request': request,
    });
    if (result['accepted'] != true) return false;
    _images[index] = bytes;
    for (final index in result['evict'] as List) {
      _images.remove(index);
    }
    return true;
  }

  Future<void> toggle() async {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    var res = scheduler.send(const {'op': 'toggle'});
    _applyActions(res);
    if (res['decision'] == 'needLoad') {
      await load();
      res = scheduler.send(const {'op': 'startPlaybackAfterLoad'});
      _applyActions(res);
    }
    if (res['decision'] != 'play') return;
    final startIndex = (res['startIndex'] as num).toInt();
    await show(startIndex);
    _schedule();
  }

  void _schedule() {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    final res = scheduler.send(const {'op': 'scheduleNext'});
    _applyActions(res);
  }

  void pause({bool notify = true}) {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    final res = scheduler.send({'op': 'pause', 'notify': notify});
    _applyActions(res);
  }

  Future<void> seek(int value) async {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    final res = scheduler.send({'op': 'seek', 'value': value});
    _applyActions(res);
    await show(value);
  }

  void live() {
    final scheduler = _scheduler;
    if (scheduler == null || _disposed) return;
    final res = scheduler.send(const {'op': 'live'});
    _applyActions(res);
  }

  @override
  void dispose() {
    _disposed = true;
    final scheduler = _scheduler;
    if (scheduler != null) {
      final res = scheduler.send(const {'op': 'dispose'});
      _applyActions(res);
      scheduler.close();
    } else {
      _releaseCloudWait();
      _cancelTimer();
      _images.clear();
    }
    _client.close();
    frame.dispose();
    super.dispose();
  }
}
