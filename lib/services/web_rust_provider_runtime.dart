import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/eew_event_group.dart';
import '../models/station_history_frame.dart';
import '../models/typhoon_data.dart';
import '../models/unified_quake_data.dart';
import '../models/web_station_recorder_intent.dart';
import '../providers/quake_provider.dart';
import '../providers/quake_provider_factory.dart';
import 'obs_automation_input_service.dart';
import 'web_rust_bootstrap.dart';
import 'web_rust_event_owner.dart';
import 'web_typhoon_owner_ready.dart';
import 'web_wolfx_socket_host.dart';
import 'web_wolfx_detail_http_host.dart';
import 'sources/web_typhoon_poll_candidate.dart';
import 'sources/web_typhoon_provider_lifecycle.dart';
import '../models/source_status.dart';

enum WebRustProviderState { opening, ready, unavailable, closed }

typedef WebTyphoonCandidateBuilder =
    WebTyphoonPollCandidate<TyphoonData> Function(
      WebRustEventOwner owner,
      void Function(List<TyphoonData>) publish,
    );

/// Browser host capabilities. Rust supplies intent/order; implementations
/// must only execute it, not independently reapply acceptance rules.
final class WebRustProviderHosts {
  const WebRustProviderHosts({
    required this.event,
    required this.obsLifecycle,
    required this.recorder,
    required this.abort,
  });

  final void Function(UnifiedQuakeData, bool isUpdate) event;
  final void Function(UnifiedQuakeData, ObsUnifiedEventPhase) obsLifecycle;
  final void Function(WebStationRecorderIntent) recorder;
  final void Function() abort;
}

/// Alternate owner for the actual Provider created by the application factory.
/// It must replace, never accompany, legacy live source/event wiring.
final class WebRustProviderRuntime {
  WebRustProviderRuntime._(
    this.provider,
    this._bootstrap,
    this._hosts,
    this._shapeContext,
    this._clockUs,
  );

  final QuakeProvider provider;
  final WebRustBootstrap _bootstrap;
  final WebRustProviderHosts _hosts;
  WebTyphoonProviderLifecycle<TyphoonData>? _typhoonLifecycle;
  final Map<String, Object?> Function(Map<String, Object?>) _shapeContext;
  final int Function()? _clockUs;
  WebWolfxSocketHost? _wolfxSocket;
  List<Uri>? _wolfxUrls;
  WebWolfxDetailHttpHost? _wolfxDetail;
  int _wolfxDetailSelectionEpoch = 0;
  final _state = ValueNotifier(WebRustProviderState.opening);
  ValueListenable<WebRustProviderState> get state => _state;

  static bool _pageSessionReserved = false;
  static bool get hasPageSession => _pageSessionReserved;

  static Future<WebRustProviderRuntime> open({
    required SharedPreferences prefs,
    required WebRustProviderHosts hosts,
    WebTyphoonCandidateBuilder? createTyphoonCandidate,
    // Optional alternate ingress, after restore/Worker ready. Register any
    // cleanup with hosts.abort before opening a transport.
    Future<void> Function(Future<void> Function(UnifiedQuakeData))?
    activateIngress,
    @visibleForTesting int Function()? clockUs,
    @visibleForTesting Map<String, Object?> Function()? fixtureContext,
  }) async {
    if (_pageSessionReserved || WebTyphoonStandaloneReservation.held) {
      throw StateError('A Rust Web Provider already owns this page');
    }
    _pageSessionReserved = true;
    try {
      return await _open(
        prefs,
        hosts,
        activateIngress,
        createTyphoonCandidate,
        clockUs,
        fixtureContext,
      );
    } catch (_) {
      _pageSessionReserved = false;
      rethrow;
    }
  }

  static Future<WebRustProviderRuntime> _open(
    SharedPreferences prefs,
    WebRustProviderHosts hosts,
    Future<void> Function(Future<void> Function(UnifiedQuakeData))?
    activateIngress,
    WebTyphoonCandidateBuilder? createTyphoonCandidate,
    int Function()? clockUs,
    Map<String, Object?> Function()? fixtureContext,
  ) async {
    final openedHistory = Completer<List<EewEventGroup>>();
    late final WebRustBootstrap bootstrap;
    late final WebRustProviderRuntime result;
    Map<String, Object?> shape(Map<String, Object?> context) => {
      ...context,
      ...?fixtureContext?.call(),
    };
    WebRustEventOwner owner() => bootstrap.owner;
    final provider = createRhythmQuakeProvider(
      prefs,
      bindTyphoonHost: false,
      bindRuntime: (volcanoPush) => QuakeProvider(
        jmaVolcanoPushEnabled: volcanoPush,
        nativeUnifiedEvents: false,
        startCatalogServices: false,
        isolatedTyphoonLayerControl: createTyphoonCandidate == null
            ? null
            : (enabled) async {
                await result._typhoonLifecycle?.setEnabled(enabled);
              },
        rustEewVoiceReports: false,
        rustEewCountdown: false,
        webRuntimeStartupHistory: () => openedHistory.future,
        isolatedHistoryRestore: (_, _, _) => openedHistory.future,
        isolatedJmaObservedMap: (summary) async {
          if (result.state.value != WebRustProviderState.ready ||
              result._wolfxDetail == null ||
              !(prefs.getBool('api_source_wolfx_enabled') ?? true)) {
            return null;
          }
          final epoch = result._wolfxDetailSelectionEpoch;
          final value = await owner().wolfxDetailObservedMap(
            summary,
            DateTime.now().microsecondsSinceEpoch,
          );
          return result.state.value == WebRustProviderState.ready &&
                  epoch == result._wolfxDetailSelectionEpoch &&
                  (prefs.getBool('api_source_wolfx_enabled') ?? true)
              ? value
              : null;
        },
        isolatedProductSlotSubmit: (source, event) =>
            owner().submitProductSlot(source, event),
        isolatedCatalogUpsert: (bucket, current, incoming, replayOnly) =>
            owner().upsertBucketAsync(
              bucket,
              current,
              incoming,
              replayOnly,
              clockUs: clockUs?.call(),
            ),
        isolatedCatalogProject:
            (
              buckets, {
              required sourceFilter,
              required magnitudeFilter,
              required bucketFilters,
            }) async {
              await openedHistory.future;
              return owner().projectCatalog(
                buckets,
                sourceFilter: sourceFilter,
                magnitudeFilter: magnitudeFilter,
                bucketFilters: bucketFilters,
                clockUs: clockUs?.call(),
              );
            },
        isolatedUnifiedSubmit:
            (
              event,
              context, {
              required alreadyAccepted,
              required suppressEffects,
            }) => owner().admitUnified(
              event,
              shape(context),
              clockUs: clockUs?.call(),
              alreadyAccepted: alreadyAccepted,
              suppressEffects: suppressEffects,
            ),
        isolatedLpgmControl: (event, clearId, context) => clearId != null
            ? owner().clearJmaLpgm(clearId, clockUs: clockUs?.call())
            : owner().admitUnified(
                event!,
                shape(context),
                clockUs: clockUs?.call(),
                lpgmDirect: true,
              ),
        // Bootstrap seeds exactly once; presence enables ACK application.
        isolatedStationArchiveSeed: (_, _) async {},
      ),
    );
    bootstrap = WebRustBootstrap(
      getPreferences: () async => prefs,
      historyStoragePrefix: QuakeProvider.webRuntimeHistoryKey,
      loadHistory: provider.readWebRuntimeHistory,
      context: () => shape(provider.boundWebContext),
      createOwner: (failed) {
        late final WebRustEventOwner session;
        session = WebRustEventOwner(
          onBatch: (_) {},
          onError: (error) {
            failed(error);
            result._transportUnavailable();
          },
          onUnifiedBatch: (batch, pool) {
            if (result.state.value != WebRustProviderState.ready) return;
            provider.acceptIsolatedUnifiedBatch(
              batch,
              pool,
              effect: hosts.event,
              obsLifecycle: hosts.obsLifecycle,
              recorder: hosts.recorder,
              exportPreferences: () async =>
                  (await session.exportPreferenceRows()).rows,
            );
          },
          onRecorderStopped: hosts.recorder,
          onWolfxSocket: (actions) => result._wolfxSocket?.apply(actions),
          onWolfxDetail: (actions) => result._wolfxDetail?.apply(actions),
        );
        return session;
      },
    );
    result = WebRustProviderRuntime._(
      provider,
      bootstrap,
      hosts,
      shape,
      clockUs,
    );
    try {
      final history = await bootstrap.open(manualClock: clockUs != null);
      openedHistory.complete(history);
      await provider.boundWebHistoryReady;
      if (!bootstrap.isReady) throw StateError('Rust Web startup disconnected');
      result._state.value = WebRustProviderState.ready;
      if (createTyphoonCandidate != null) {
        final typhoon = createTyphoonCandidate(
          owner(),
          (rows) => result._typhoonLifecycle?.acceptsSnapshot(rows),
        );
        final lifecycle = WebTyphoonProviderLifecycle<TyphoonData>(
          start: typhoon.start,
          refresh: typhoon.refresh,
          stop: () => typhoon.stop(clearState: true),
          abandon: typhoon.abandon,
          publish: provider.ingestExternalTyphoons,
          reportFailure: (error, stack) => FlutterError.reportError(
            FlutterErrorDetails(exception: error, stack: stack, library: 'Rust Web typhoon'),
          ),
        );
        result._typhoonLifecycle = lifecycle;
        provider.setTyphoonLayerEnabled(
          prefs.getBool('map_overlay_typhoonLayer') ?? false,
        );
      }
      if (activateIngress != null) {
        await activateIngress(result.ingest);
        result._requireReady();
      }
      return result;
    } catch (_) {
      if (!openedHistory.isCompleted) openedHistory.complete(const []);
      if (result.state.value != WebRustProviderState.closed) {
        try {
          result.disconnect();
        } finally {
          provider.dispose();
        }
      }
      rethrow;
    }
  }

  void _transportUnavailable() {
    if (state.value == WebRustProviderState.unavailable ||
        state.value == WebRustProviderState.closed) {
      return;
    }
    _wolfxSocket?.dispose();
    _wolfxDetail?.dispose();
    _typhoonLifecycle?.detach();
    if (_typhoonLifecycle != null) provider.setTyphoonLayerEnabled(false);
    _state.value = WebRustProviderState.unavailable;
    _hosts.abort();
  }

  void disconnect() {
    _typhoonLifecycle?.detach();
    _bootstrap.disconnect();
    _transportUnavailable();
  }

  void _requireReady() {
    if (state.value != WebRustProviderState.ready) {
      throw StateError('Rust Web event intake is unavailable');
    }
  }

  Future<void> ingest(UnifiedQuakeData event) async {
    _requireReady();
    await provider.submitBoundWebEvent(event);
  }

  /// Explicit loopback-only activation. Product networking is not enabled by
  /// this alternate runtime; all three legacy URL slots must be supplied.
  Future<void> startWolfxLoopback(List<Uri> urls) async {
    _requireReady();
    if (urls.length != 3 ||
        urls.any(
          (uri) =>
              uri.scheme != 'ws' ||
              uri.host != '127.0.0.1' ||
              !uri.hasPort ||
              uri.userInfo.isNotEmpty,
        )) {
      throw ArgumentError('Wolfx validation expects three localhost WS URLs');
    }
    if (_clockUs != null) {
      throw StateError('Physical Wolfx socket requires the Worker clock');
    }
    if (_wolfxUrls != null && !listEquals(urls, _wolfxUrls)) {
      throw StateError('Cannot replace transport slots within a session');
    }
    final session = _bootstrap.owner;
    _wolfxUrls ??= List.unmodifiable(urls);
    _wolfxSocket ??= WebWolfxSocketHost(
      urls: _wolfxUrls!,
      control: (op, generation) =>
          session.wolfxSocketControl(op, generation: generation),
      deliver: (text, generation) async {
        await session.ingestWolfxCwaText(
          text,
          _shapeContext(provider.boundWebContext),
          enabled: provider.isEewChannelEnabled('cwaEew'),
          socketGeneration: generation,
          sourceEnabled: {
            for (final source in ['cwaEew', 'jmaEew', 'ceaEew'])
              source: provider.isEewChannelEnabled(source),
          },
        );
      },
      status: (status) => provider.updateSourceStatus(
        'Wolfx',
        SourceStatus.values.byName(status),
      ),
      error: (_) {
        if (state.value == WebRustProviderState.ready) disconnect();
      },
    );
    await session.wolfxSocketControl('wolfxSocketStart');
  }

  Future<void> stopWolfxSocket() async {
    _requireReady();
    if (_wolfxSocket == null) return;
    await _bootstrap.owner.wolfxSocketControl('wolfxSocketStop');
  }

  /// Browser loopback HTTP capability for the same event owner. The Worker
  /// publishes ordinary detail and LPGM products; the host only moves bytes.
  Future<void> startWolfxDetailLoopback(Uri endpoint) async {
    bindWolfxDetailLoopback(endpoint);
    ++_wolfxDetailSelectionEpoch;
    await _bootstrap.owner.wolfxDetailCommand('wolfxDetailStart');
  }

  /// Bind the host without starting live polls; a history selection may
  /// obtain details on demand through the existing Worker.
  void bindWolfxDetailLoopback(Uri endpoint) {
    _requireReady();
    if (endpoint.scheme != 'http' ||
        endpoint.host != '127.0.0.1' ||
        !endpoint.hasPort ||
        endpoint.userInfo.isNotEmpty ||
        _clockUs != null) {
      throw ArgumentError(
        'Wolfx detail must use a real localhost HTTP endpoint and Worker clock',
      );
    }
    if (_wolfxDetail != null && _wolfxDetail!.endpoint != endpoint) {
      throw StateError('Cannot change the bound Wolfx detail endpoint');
    }
    final owner = _bootstrap.owner;
    _wolfxDetail ??= WebWolfxDetailHttpHost(
      endpoint: endpoint,
      reply: (id, status, bodyBase64) async {
        if (state.value != WebRustProviderState.ready) return;
        try {
          final context = _shapeContext(provider.boundWebContext);
          await owner.wolfxDetailCommand(
            'wolfxDetailResponse',
            id: id,
            status: status,
            bodyBase64: bodyBase64,
            nowUs: context['nowUs'] as int,
            context: context,
          );
        } catch (_) {
          if (state.value == WebRustProviderState.ready) disconnect();
        }
      },
    );
  }

  Future<void> stopWolfxDetail() async {
    _requireReady();
    ++_wolfxDetailSelectionEpoch;
    await _bootstrap.owner.wolfxDetailCommand('wolfxDetailStop');
  }

  Future<Map<String, Object?>> readWolfxDetailSelection() async {
    _requireReady();
    final time = _shapeContext(provider.boundWebContext)['nowUs'] as int;
    return _bootstrap.owner.wolfxDetailSnapshot(time);
  }

  /// Input for the dedicated Wolfx CWA lane. The host provides original
  /// text and sends back any Rust-produced control text on that same lane.
  Future<String> receiveWolfxCwaText(
    String text, {
    required void Function(String) sendText,
  }) async {
    _requireReady();
    final reply = await _bootstrap.owner.ingestWolfxCwaText(
      text,
      _shapeContext(provider.boundWebContext),
      enabled: provider.isEewChannelEnabled('cwaEew'),
      clockUs: _clockUs?.call(),
    );
    _requireReady();
    if (reply.pong case final pong?) sendText(pong);
    return reply.status;
  }

  Future<void> recordStationFrame(
    StationHistoryFrame frame, {
    required bool enabled,
    @visibleForTesting int? clockUs,
  }) async {
    _requireReady();
    final targets = await _bootstrap.owner.routeStationArchiveFrame(
      frame,
      enabled: enabled,
      clockUs: clockUs,
    );
    _requireReady();
    provider.acceptIsolatedStationArchiveFrame(frame, targets);
  }

  Future<void> close() async {
    if (state.value == WebRustProviderState.closed) return;
    _state.value = WebRustProviderState.closed;
    _typhoonLifecycle?.detach();
    try {
      await _bootstrap.close();
    } catch (_) {
      _hosts.abort();
      rethrow;
    } finally {
      _wolfxSocket?.dispose();
      _wolfxDetail?.dispose();
      try {
        provider.dispose();
      } finally {
        _pageSessionReserved = false;
      }
    }
  }
}
