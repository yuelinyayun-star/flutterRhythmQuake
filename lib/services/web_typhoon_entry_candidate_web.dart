import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/typhoon_data.dart';
import '../providers/quake_provider.dart';
import '../providers/quake_provider_factory.dart';
import 'sources/api_json_decoder.dart';
import 'sources/jian_get_rate_limit.dart';
import 'sources/typhoon_service.dart';
import 'sources/web_typhoon_poll_candidate.dart';
import 'sources/web_typhoon_preferences_cache_candidate.dart';
import 'sources/web_typhoon_provider_lifecycle.dart';
import 'web_rust_event_owner.dart';
import 'web_rust_provider_runtime.dart';
import 'web_typhoon_owner_ready.dart';

const _formalLiveCandidate = bool.fromEnvironment(
  'RQ_WEB_FORMAL_LIVE_EVENT_OWNER_CANDIDATE', // offline A/B can explicitly disable
  defaultValue: true,
);

QuakeProvider createEntryQuakeProvider(SharedPreferences prefs) {
  final binding = _StandaloneWebTyphoonBinding(prefs);
  final provider = createRhythmQuakeProvider(
    prefs,
    bindTyphoonHost: false,
    bindRuntime: (volcano) => QuakeProvider(
      jmaVolcanoPushEnabled: volcano,
      standaloneWebTyphoonOwner: true,
      formalWebLiveCandidate: _formalLiveCandidate,
      isolatedTyphoonLayerControl: binding.setEnabled,
      disposeIsolatedTyphoonOwner: binding.dispose,
    ),
  );
  binding.publish = provider.ingestExternalTyphoons;
  binding.clearAfterFailure = () => provider.setTyphoonLayerEnabled(false);
  provider.setTyphoonLayerEnabled(
    prefs.getBool('map_overlay_typhoonLayer') ?? false,
  );
  return provider;
}

/// Single-purpose companion owner. No SourceManager/catalog/effects are
/// attached to it; their established Dart owners remain unchanged.
final class _StandaloneWebTyphoonBinding {
  _StandaloneWebTyphoonBinding(this.prefs);
  final SharedPreferences prefs;
  void Function(List<TyphoonData>)? publish;
  void Function()? clearAfterFailure;
  WebRustEventOwner? _owner;
  http.Client? _client;
  WebTyphoonProviderLifecycle<TyphoonData>? _lifecycle;
  Future<WebTyphoonProviderLifecycle<TyphoonData>>? _opening;
  bool _disposed = false;
  bool _enabled = false;
  int _epoch = 0;

  void _report(Object error, StackTrace stack) => FlutterError.reportError(
    FlutterErrorDetails(
      exception: error,
      stack: stack,
      library: 'Rust Web typhoon candidate',
    ),
  );

  Future<void> setEnabled(bool enabled) async {
    if (_disposed) return;
    _enabled = enabled;
    final ticket = ++_epoch;
    if (!enabled) {
      await _lifecycle?.setEnabled(false);
      return;
    }
    try {
      final lifecycle = await _ensureReady();
      if (_disposed || !_enabled || ticket != _epoch) return;
      await lifecycle.setEnabled(true);
    } catch (error, stack) {
      if (!_disposed && _enabled && ticket == _epoch) _report(error, stack);
    }
  }

  Future<WebTyphoonProviderLifecycle<TyphoonData>> _ensureReady() async {
    if (_lifecycle case final ready?) return ready;
    final opening = _opening ??= _open();
    try {
      return await opening;
    } finally {
      if (identical(_opening, opening)) _opening = null;
    }
  }

  Future<WebTyphoonProviderLifecycle<TyphoonData>> _open() async {
    if (!WebTyphoonStandaloneReservation.tryAcquire(
      this,
      sharedWorkerActive: WebRustProviderRuntime.hasPageSession,
    )) {
      throw StateError('A Rust Web owner already reserves this page');
    }
    late final WebRustEventOwner owner;
    try {
      owner = WebRustEventOwner(
        onBatch: (_) {},
        onError: (error) {
          if (!identical(_owner, owner)) return;
          final ready = _lifecycle != null;
          _release();
          if (!_disposed && ready && _enabled) {
            clearAfterFailure?.call();
            _report(error, StackTrace.current);
          }
        },
      );
      _owner = owner;
      await verifyWebTyphoonOwnerReady(
        request: owner.request,
        activity: owner.zjTyphoonValidation.activity,
      );
      if (_disposed || !identical(owner, _owner))
        throw StateError('Rust Web typhoon start canceled');

      final client = http.Client();
      _client = client;
      final validation = owner.zjTyphoonValidation;
      Future<CandidateTyphoonRow<TyphoonData>> decodeDetail(
        Object? raw,
        String id,
      ) async {
        await validation.detail(raw, id);
        final model = TyphoonData.fromMap(raw as Map);
        if (model == null)
          throw const FormatException('Invalid typhoon detail');
        await validation.track((raw['points'] as List).length, model.points);
        return CandidateTyphoonRow(model.tfid, model.isActive, model, raw);
      }

      final routes = WebTyphoonRouteCandidate<TyphoonData>(
        appBase: Uri.base,
        nowMs: () => DateTime.now().millisecondsSinceEpoch,
        send: (uri, headers) async {
          final result = await client.get(uri, headers: headers);
          return (status: result.statusCode, bytes: result.bodyBytes);
        },
        sendJianWithLimiter: (uri) async {
          final result = await JianGetRateLimit.run(
            () => client.get(uri).timeout(const Duration(seconds: 14)),
          );
          return (status: result.statusCode, bytes: result.bodyBytes);
        },
        decode: decodeApiJsonBytes,
        ids: validation.activity,
        detail: decodeDetail,
        // Keep the existing Jian typed DTO parsing and rate limit. Rust
        // replaces only source selection, polling and fallback arbitration.
        jianRows: (bytes) async => [
          for (final item in TyphoonService.parseJianTyphoons(
            decodeApiJsonBytes(bytes),
          ))
            CandidateTyphoonRow(item.tfid, item.isActive, item, null),
        ],
      );
      final cache = createWebTyphoonPreferencesCache<TyphoonData>(
        getPreferences: () => Future.value(prefs),
        decodeDetail: decodeDetail,
      );
      final poll = WebTyphoonPollCandidate<TyphoonData>(
        request: owner.request,
        fetchIds: routes.fetchIds,
        fetchPrimary: routes.fetchPrimary,
        fetchBackup: routes.fetchBackup,
        readCacheEnvelope: cache.readEnvelope,
        saveCache: cache.save,
        removeCache: cache.remove,
        publish: (rows) => _lifecycle?.acceptsSnapshot(rows),
        signature: (row) => row.signature,
        nowUs: () => DateTime.now().microsecondsSinceEpoch,
      );
      final lifecycle = WebTyphoonProviderLifecycle<TyphoonData>(
        start: poll.start,
        refresh: poll.refresh,
        stop: () => poll.stop(clearState: true),
        abandon: poll.abandon,
        publish: (rows) => publish?.call(rows),
        reportFailure: (error, stack) {
          clearAfterFailure?.call();
          _report(error, stack);
        },
      );
      _lifecycle = lifecycle;
      return lifecycle;
    } catch (_) {
      _release();
      rethrow;
    }
  }

  void _release() {
    _lifecycle?.detach();
    _lifecycle = null;
    _client?.close();
    _client = null;
    _owner?.dispose();
    _owner = null;
    WebTyphoonStandaloneReservation.release(this);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _enabled = false;
    ++_epoch;
    publish = null;
    clearAfterFailure = null;
    _release();
  }
}
