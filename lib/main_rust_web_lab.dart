// Explicit offline Flutter Web target; not the production entry point.
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:provider/provider.dart';

import 'core/event_animation_clock.dart';
import 'core/travel_time_service.dart';
import 'models/eew_event_group.dart';
import 'models/jma_lpgm_bulletin.dart';
import 'models/native_wave_frame.dart';
import 'models/quake_message.dart';
import 'models/station_history_frame.dart';
import 'models/source_status.dart';
import 'models/unified_quake_data.dart';
import 'models/web_station_recorder_intent.dart';
import 'providers/quake_provider.dart';
import 'services/eew_history_store.dart';
import 'services/event_bus.dart';
import 'services/obs_automation_input_service.dart';
import 'services/quake_event_adapter.dart';
import 'services/sources/jma_lpgm_service.dart';
import 'services/sources/wolfx_service.dart';
import 'services/sources/wolfx_jma_detail_feed.dart';
import 'services/sources/wolfx_jma_detail_decoder_portable.dart' as old_detail;
import 'services/sound_effect_service.dart';
import 'services/tts_service.dart';
import 'services/web_rust_bootstrap.dart';
import 'services/web_rust_provider_runtime.dart';
import 'services/web_rust_event_owner.dart';
import 'services/rust_unified_event_wire.dart';
import 'widgets/map/web_rust_wave_layer.dart';
import 'widgets/ui/unified_alert_card.dart';

@JS('localStorage')
external _LabLocalStorage get _localStorage;

extension type _LabLocalStorage._(JSObject _) implements JSObject {
  external JSString? getItem(JSString key);
}

class _LocalDetailClient extends http.BaseClient {
  _LocalDetailClient(this.endpoint);
  final Uri endpoint;
  final _client = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.url.host != 'api.wolfx.jp' ||
        request.url.path != '/jma_earthquake_detail.json' ||
        request.method != 'GET') {
      throw StateError('Unexpected old detail request');
    }
    return _client.send(
      http.Request('GET', endpoint)..headers.addAll(request.headers),
    );
  }

  @override
  void close() => _client.close();
}

void main() => runApp(const MaterialApp(home: _RustWaveLab()));

class _RustWaveLab extends StatefulWidget {
  const _RustWaveLab();

  @override
  State<_RustWaveLab> createState() => _RustWaveLabState();
}

class _RustWaveLabState extends State<_RustWaveLab> {
  WebRustEventOwner? _owner;
  int _fakeEffects = 0;
  List<UnifiedQuakeData> _boundUnifiedViews = const [];
  NativeWaveSnapshot? _waves;
  QuakeMessage? _marker;
  final _waveMapKey = GlobalKey();
  static const _receiver = LatLng(35.68, 139.69);
  List<int> _tokens = const [];
  bool _busy = false;
  String _status = '未启动';
  int _frames = 0;
  Completer<void>? _automatic;

  @override
  void initState() {
    super.initState();
    if (Uri.base.host == '127.0.0.1') {
      if (Uri.base.queryParameters['verify'] == 'activation')
        unawaited(_verifyActivationOnly());
      if (Uri.base.queryParameters['verify'] == '1') unawaited(_verify());
      if (Uri.base.queryParameters['verify'] == 'http-detail') {
        unawaited(
          _verifyHttpDetail(
            product: Uri.base.queryParameters['product'] ?? 'VXSE53',
          ),
        );
      }
    }
  }

  void _change(VoidCallback update) {
    if (mounted) setState(update);
  }

  Future<Map<String, Object?>> _fixture() async {
    final response = await http.get(Uri.base.resolve('rq_lab_kumamoto.json'));
    if (response.statusCode != 200) {
      throw StateError('无法读取离线熊本样本 (${response.statusCode})');
    }
    return (jsonDecode(response.body) as Map).cast<String, Object?>();
  }

  void _batch(Map<String, Object?> batch) {
    final actions = batch['actions'];
    if (actions is List) {
      _fakeEffects += actions
          .where(
            (action) =>
                action is List &&
                action.isNotEmpty &&
                action.first == 'effects',
          )
          .length;
    }
    final rows = batch['active'];
    final wave = batch['eewWaves'];
    _change(() {
      if (rows is List) _tokens = rows.cast<int>().toList(growable: false);
      if (wave is Map) {
        _waves = NativeWaveSnapshot.decode(wave);
        if (_waves!.status == 'ready' && _waves!.frames.isNotEmpty) {
          _frames++;
          if (_automatic case final c? when _frames >= 2 && !c.isCompleted) {
            c.complete();
          }
        }
      }
    });
  }

  // View DTO for the immutable saved input only. Rust assigns the admitted
  // token, and the map never draws a frame for a different token.
  QuakeMessage _fixtureMarker(Map<String, Object?> fixture) {
    final row = (fixture['admit'] as Map)['event'] as Map;
    return QuakeMessage(
      source: QuakeSourceType.jma_fan,
      eventId: row['eventId'] as String,
      location: row['hypocenter'] as String,
      magnitude: (row['magnitude'] as num).toDouble(),
      latitude: (row['lat'] as num).toDouble(),
      longitude: (row['lng'] as num).toDouble(),
      depth: (row['depth'] as num).toDouble(),
      originTime: DateTime.parse(row['originTime'] as String),
      timeZone: row['timeZone'] as int,
    );
  }

  Future<void> _requireSnapshotRenderer() async {
    await WidgetsBinding.instance.endOfFrame;
    if (_waveMapKey.currentContext?.findRenderObject()?.attached != true) {
      throw StateError('Production wave renderer was not attached');
    }
    final legacy = EventAnimationClock.instance;
    if (legacy.activeLeaseCount != 0 ||
        legacy.isRunning ||
        TravelTimeService().isLoaded) {
      throw StateError('Legacy Flutter wave path ran beside the Worker');
    }
  }

  Future<void> _open(
    Map<String, Object?> fixture, {
    required bool manual,
    Map<String, List<String>>? restoredRows,
  }) async {
    await _stop();
    if (!mounted) return;
    _change(() {
      _waves = null;
      _tokens = const [];
      _frames = 0;
      _fakeEffects = 0;
      _boundUnifiedViews = const [];
      _marker = _fixtureMarker(fixture);
      _status = '连接 Rust Worker';
    });
    final owner = WebRustEventOwner(
      onBatch: _batch,
      onUnifiedBatch: (batch, pool) {
        final display = batch['jmaLpgmDisplay'] as Map;
        _boundUnifiedViews = [
          for (final token in display['active'] as List) pool[token]!,
        ];
      },
      onError: (error) {
        if (_automatic case final c? when !c.isCompleted) {
          c.completeError(error);
        }
        _change(() => _status = error.toString());
      },
    );
    _owner = owner;
    await owner.request({'kind': 'start', 'manualClock': manual});
    if (restoredRows != null) {
      await owner.importPreferenceRows(restoredRows, clockUs: 0);
    }
    await owner.readyUnified(clockUs: 0);
    await owner.request({
      'kind': 'command',
      'clockUs': 0,
      'command': fixture['watch'],
    });
    final admit = fixture['admit'] as Map;
    await owner.admitUnified(
      UnifiedQuakeData.fromMap((admit['event'] as Map).cast<String, dynamic>()),
      (admit['context'] as Map).cast<String, Object?>(),
      clockUs: 0,
    );
    _change(() => _status = '熊本样本 · Rust 运行中');
  }

  Future<void> _verifyRealBrowserBootstrap(
    UnifiedQuakeData report,
    Map<String, Object?> fixtureContext,
  ) async {
    // The offline harness starts in a fresh Edge profile. This check runs
    // before the other tests replace SharedPreferences with their mocks.
    const archiveKey = 'unified_eew_history';
    const prefKey = 'background_accepted_eew_report_nums';
    const prefStorageKey = 'flutter.$prefKey';
    const marker = 'bootstrap-lab|4|1791858491000';
    final prefs = await SharedPreferences.getInstance();
    final history = EewHistoryStore(preferenceKey: archiveKey);
    final receipt = DateTime.fromMicrosecondsSinceEpoch(
      fixtureContext['nowUs'] as int,
      isUtc: true,
    );
    final group = EewEventGroup(
      eventId: report.eventId,
      firstArrivedAt: receipt,
      reports: [report.copyWith(arrivedAt: receipt)],
    );
    await history.save(prefs, [group]);
    if (!await prefs.setStringList(prefKey, [marker])) {
      throw StateError('Real browser preferences refused the fixture');
    }
    final before = _localStorage.getItem(prefStorageKey.toJS)?.toDart;
    final beforeIndex = _localStorage
        .getItem('flutter.${archiveKey}_index_v2'.toJS)
        ?.toDart;
    if (before == null || beforeIndex == null) {
      throw StateError(
        'History and preferences did not reach browser localStorage',
      );
    }

    var workers = 0;
    final oldErrorCallbacks = <void Function(Object)>[];
    WebRustEventOwner makeOwner(void Function(Object) failed) {
      workers++;
      oldErrorCallbacks.add(failed);
      return WebRustEventOwner(
        onBatch: (_) {},
        onError: failed,
        onUnifiedBatch: (_, _) {},
      );
    }

    Future<List<EewEventGroup>> load(SharedPreferences storage) =>
        EewHistoryStore(preferenceKey: archiveKey)
            .restoreForStartup(storage, migrateLegacy: false);

    final blocked = WebRustBootstrap(
      createOwner: makeOwner,
      loadHistory: load,
      historyStoragePrefix: archiveKey,
      context: () => fixtureContext,
      checkStorage: (storage) async {
        // Deliberately exceed the real browser storage quota on a throwaway
        // probe key in this offline profile. Existing rows must stay intact.
        const scratch = 'rq_lab_bootstrap_quota_probe';
        var denied = false;
        try {
          denied = !await storage.setString(
            scratch,
            ''.padRight(6 * 1024 * 1024, 'x'),
          );
        } catch (_) {
          denied = true;
        } finally {
          await storage.reload();
          if (storage.containsKey(scratch)) await storage.remove(scratch);
        }
        if (!denied) throw StateError('Fixture did not hit the browser quota');
        throw StateError('Browser quota denied startup preflight');
      },
    );
    var denied = false;
    try {
      await blocked.open(manualClock: true);
    } catch (e) {
      denied = e.toString().contains('quota denied');
    }
    if (!denied || workers != 0 || blocked.isReady) {
      throw StateError('A denied storage preflight still created an owner');
    }
    if (_localStorage.getItem(prefStorageKey.toJS)?.toDart != before ||
        _localStorage.getItem('flutter.${archiveKey}_index_v2'.toJS)?.toDart !=
            beforeIndex) {
      throw StateError('An unsuccessful boot overwrote the existing archive');
    }

    final session = WebRustBootstrap(
      createOwner: makeOwner,
      loadHistory: load,
      historyStoragePrefix: archiveKey,
      context: () => fixtureContext,
    );
    Future<void> check() async {
      final restored = await session.open(manualClock: true);
      final checkpoint = await session.owner.exportPreferenceRows();
      if (restored.length != 1 ||
          restored.single.eventId != report.eventId ||
          restored.single.latest.reportNumText != report.reportNumText ||
          !(checkpoint.rows[prefKey]?.contains(marker) ?? false)) {
        throw StateError(
          'Whatever opened did not recover the durable checkpoint',
        );
      }
    }

    try {
      await check();
      final previous = session.owner;
      final inFlight = previous.exportPreferenceRows().then(
        (_) => false,
        onError: (Object _) => true,
      );
      session.disconnect();
      if (!await inFlight || session.isReady) {
        throw StateError('Old Worker returned data after disconnect');
      }
      await check();
      final current = session.owner;
      oldErrorCallbacks.first(StateError('intentionally delayed worker error'));
      if (workers != 2 ||
          !session.isReady ||
          !identical(session.owner, current)) {
        throw StateError('Prior Worker error closed the recovered owner');
      }
      await session.close();
      if (session.isReady) throw StateError('Graceful close left owner ready');
    } finally {
      session.disconnect();
    }
  }

  Future<void> _verifyActivationOnly() async {
    Map<String, Object?> result;
    try {
      final c = (await _fixture())['admit'] as Map;
      await _verifyActivationBoundary(
        UnifiedQuakeData.fromMap((c['event'] as Map).cast<String, Object?>()),
        (c['context'] as Map).cast<String, Object?>(),
      );
      result = {'ok': true, 'case': 'activation-boundary'};
    } catch (error, stack) {
      result = {'ok': false, 'error': '$error', 'stack': '$stack'};
    }
    await http.post(Uri.base.resolve('result'), body: jsonEncode(result));
  }

  Future<void> _verifyActivationBoundary(
    UnifiedQuakeData report,
    Map<String, Object?> fixtureContext,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final effects = <String>[];
    var aborts = 0;
    final hosts = WebRustProviderHosts(
      event: (event, _) => effects.add(event.eventId),
      obsLifecycle: (_, _) {},
      recorder: (_) {},
      abort: () => aborts++,
    );
    final sentinel = StateError('controlled ingress failure');
    var failureSeen = false;
    try {
      await WebRustProviderRuntime.open(
        prefs: prefs,
        hosts: hosts,
        clockUs: () => 0,
        fixtureContext: () => fixtureContext,
        activateIngress: (_) async => throw sentinel,
      );
    } catch (error) {
      failureSeen = identical(error, sentinel);
    }
    if (!failureSeen || aborts != 1 || effects.isNotEmpty) {
      throw StateError('Failed activation did not abort once without effects');
    }
    final entered = Completer<void>();
    final release = Completer<void>();
    final opening = WebRustProviderRuntime.open(
      prefs: prefs,
      hosts: hosts,
      clockUs: () => 0,
      fixtureContext: () => fixtureContext,
      activateIngress: (ingest) async {
        entered.complete();
        await release.future;
        await ingest(report);
        await ingest(report);
      },
    );
    await Future.any<void>([
      entered.future,
      opening.then<void>((_) => throw StateError('Missing ingress callback')),
    ]);
    final second =
        await WebRustProviderRuntime.open(
          prefs: prefs,
          hosts: hosts,
          clockUs: () => 0,
          fixtureContext: () => fixtureContext,
        ).then(
          (_) => false,
          onError: (Object error) =>
              error.toString().contains('owns this page'),
        );
    release.complete();
    final owner = await opening;
    try {
      var pending = owner
          .ingest(report)
          .then((_) => false, onError: (Object _) => true);
      final closed = owner.close();
      await closed;
      await pending; // A late ingest ACK must not revive the closed owner.
      if (!second ||
          effects.join(',') != report.eventId ||
          owner.state.value != WebRustProviderState.closed) {
        throw StateError('Duplicate owner, effects, or publish after close');
      }
      final next = await WebRustProviderRuntime.open(
        prefs: prefs,
        hosts: hosts,
        clockUs: () => 0,
        fixtureContext: () => fixtureContext,
      );
      await owner.close();
      try {
        if (next.state.value != WebRustProviderState.ready) {
          throw StateError('Stale close reached the replacement owner');
        }
      } finally {
        await next.close();
      }
    } finally {
      await owner.close();
    }
  }

  Future<void> _verifyProductionProviderBinding(
    UnifiedQuakeData report,
    Map<String, Object?> fixtureContext,
  ) async {
    final effects = <String>[];
    var obs = 0;
    var aborts = 0;
    final prefs = await SharedPreferences.getInstance();
    final hosts = WebRustProviderHosts(
      event: (event, _) => effects.add(event.eventId),
      obsLifecycle: (_, _) => obs++,
      recorder: (_) {},
      abort: () => aborts++,
    );
    Future<WebRustProviderRuntime> open() => WebRustProviderRuntime.open(
      prefs: prefs,
      hosts: hosts,
      clockUs: () => 0,
      fixtureContext: () => fixtureContext,
    );
    final opening = open();
    final refused = await open().then(
      (_) => false,
      onError: (Object error) => error.toString().contains('owns this page'),
    );
    final runtime = await opening;
    if (!refused) throw StateError('Two startup owners reserved the page');
    final provider = runtime.provider;
    final card = GlobalKey();
    final unavailable = GlobalKey();
    final layer = OverlayEntry(
      builder: (_) => ChangeNotifierProvider<QuakeProvider>.value(
        value: provider,
        child: ValueListenableBuilder(
          valueListenable: runtime.state,
          builder: (_, state, _) => Material(
            child: state != WebRustProviderState.ready
                ? Text('Rust Web 不可用', key: unavailable)
                : Consumer<QuakeProvider>(
                    builder: (_, value, _) {
                      final active = value.unifiedEvents.firstOrNull;
                      return active == null
                          ? const SizedBox.shrink()
                          : UnifiedAlertCard(key: card, event: active);
                    },
                  ),
          ),
        ),
      ),
    );
    Overlay.of(context).insert(layer);
    Future<void> painted() async {
      await Future<void>.delayed(const Duration(milliseconds: 32));
      await WidgetsBinding.instance.endOfFrame;
    }

    final legacyOnly = QuakeMessage(
      source: QuakeSourceType.wolfx,
      eventId: 'only-on-legacy-bus',
      location: 'No legacy intake',
      magnitude: 5,
      latitude: 32,
      longitude: 130,
      depth: 10,
      originTime: DateTime.now(),
    );
    try {
      if (provider.eewHistory.firstOrNull?.eventId != report.eventId) {
        throw StateError('Production factory did not bind restored history');
      }
      QuakeEventBus().publish(legacyOnly);
      await painted();
      if (provider.currentEvent != null ||
          provider.unifiedEvents.isNotEmpty ||
          effects.isNotEmpty ||
          obs != 0 ||
          card.currentWidget != null) {
        throw StateError('Legacy Dart intake still running beside the Worker');
      }
      await runtime.ingest(report);
      await runtime.ingest(report);
      await painted();
      if (provider.unifiedEvents.single.eventId != report.eventId ||
          (card.currentWidget as UnifiedAlertCard?)?.event.eventId !=
              report.eventId ||
          effects.join(',') != report.eventId ||
          obs != 1) {
        throw StateError(
          'Actual application card/effects did not use one Rust owner',
        );
      }
      final pending = runtime
          .ingest(report)
          .then((_) => false, onError: (Object _) => true);
      runtime.disconnect();
      runtime.disconnect();
      QuakeEventBus().publish(legacyOnly);
      final rejected = await runtime
          .ingest(report)
          .then((_) => false, onError: (Object _) => true);
      await painted();
      if (!await pending ||
          !rejected ||
          aborts != 1 ||
          unavailable.currentWidget == null ||
          card.currentWidget != null ||
          effects.length != 1 ||
          obs != 1) {
        throw StateError('Disconnected factory did not fail closed');
      }
    } finally {
      layer.remove();
      await painted();
      await runtime.close();
    }
    final reopened = await open();
    try {
      if (reopened.state.value != WebRustProviderState.ready ||
          reopened.provider.eewHistory.firstOrNull?.eventId != report.eventId ||
          reopened.provider.unifiedEvents.isNotEmpty) {
        throw StateError('Reopened Provider retained detached active state');
      }
    } finally {
      await reopened.close();
    }
  }

  Future<void> _verifyWolfxRawProvider() async {
    final response = await http.get(Uri.base.resolve('rq_lab_cwa.json'));
    final command = (jsonDecode(response.body) as Map)['command'] as Map;
    final fixture = Map<String, Object?>.from(command['context'] as Map);
    final original = Map<String, dynamic>.from(
      (command['event'] as Map)['sourcePayload'] as Map,
    );
    final now = DateTime.fromMicrosecondsSinceEpoch(
      fixture['nowUs'] as int,
      isUtc: true,
    );
    final tts = TtsService();
    final sound = SoundEffectService();
    final oldTts = tts.enabled;
    final oldSound = sound.enabled;
    tts.enabled = false;
    sound.enabled = false;
    SharedPreferences.setMockInitialValues({
      'eew_channel_enabled_cwaEew': false,
    });
    final old = QuakeProvider(
      startCatalogServices: false,
      nativeUnifiedEvents: false,
      rustEewVoiceReports: false,
      rustEewCountdown: false,
      eewClock: () => now,
      displayNow: () => now,
    );
    final oldEffects = <String>[];
    final rustEffects = <String>[];
    old.onUnifiedEventNotified = (event, update) =>
        oldEffects.add('${event.reportNumText}:$update');
    final sent = <String>[];
    WebRustProviderRuntime? bound;
    OverlayEntry? overlay;
    try {
      await old.eewHistoryReadyForTest;
      final runtime = bound = await WebRustProviderRuntime.open(
        prefs: await SharedPreferences.getInstance(),
        fixtureContext: () => fixture,
        hosts: WebRustProviderHosts(
          event: (event, update) =>
              rustEffects.add('${event.reportNumText}:$update'),
          obsLifecycle: (_, _) {},
          recorder: (_) {},
          abort: () {},
        ),
      );
      final card = GlobalKey();
      if (!mounted) throw StateError('Lab closed before CWA card verification');
      overlay = OverlayEntry(
        builder: (_) => ChangeNotifierProvider<QuakeProvider>.value(
          value: runtime.provider,
          child: Consumer<QuakeProvider>(
            builder: (_, provider, _) {
              final event = provider.unifiedEvents.firstOrNull;
              return Material(
                child: event == null
                    ? const SizedBox.shrink()
                    : UnifiedAlertCard(key: card, event: event),
              );
            },
          ),
        ),
      );
      Overlay.of(context).insert(overlay);
      Future<String> deliver(String frame) =>
          runtime.receiveWolfxCwaText(frame, sendText: sent.add);
      if (await deliver('{"type":"heartbeat","timestamp":123}') != 'pong' ||
          (jsonDecode(sent.single) as Map)['timestamp'] != '123' ||
          await deliver('{"type":"pong"}') != 'ignored' ||
          await deliver('{"type":"jma_eew"}') != 'ignored' ||
          await deliver('{') != 'invalid' ||
          await deliver('{"OriginTime":123}') != 'invalid') {
        throw StateError('Raw Wolfx control/error handling differs');
      }

      List<Object?>? display(QuakeProvider provider) {
        final e = provider.unifiedEvents.firstOrNull;
        return e == null
            ? null
            : [
                e.eventId,
                e.source,
                e.origin,
                e.titleText,
                e.reportNumText,
                e.hypocenter,
                e.maxIntensity,
                e.className,
                e.magnitude,
                e.depth,
                e.depthText,
                e.lat,
                e.lng,
                e.originTime?.toIso8601String(),
                e.reportTime?.toIso8601String(),
                e.warnArea,
                e.isWarn,
                e.isFinal,
                e.isCanceled,
                e.apiTypeLabel,
              ];
      }

      Future<void> both(Map<String, dynamic> raw) async {
        old.handleUnifiedEventForTest(
          QuakeEventAdapter.convert('cwaEew', raw, 0)!,
        );
        if (await deliver(jsonEncode(raw)) != 'submitted' ||
            jsonEncode(display(old)) != jsonEncode(display(runtime.provider))) {
          throw StateError(
            'CWA card mismatch: ${display(old)} vs ${display(runtime.provider)}',
          );
        }
      }

      if (await deliver(jsonEncode(original)) != 'disabled' ||
          runtime.provider.unifiedEvents.isNotEmpty ||
          rustEffects.isNotEmpty) {
        throw StateError('CWA started despite persisted disabled channel');
      }
      await old.setEewChannelEnabled('cwaEew', true, persist: false);
      await runtime.provider.setEewChannelEnabled(
        'cwaEew',
        true,
        persist: false,
      );

      // Report 1 is retained Wolfx wire; later reports are declared variants
      // of it (the captured 2/3 reports come from a different provider).
      final two = {...original, 'ReportNum': 2, 'HypoCenter': '後續修正'};
      final three = {...original, 'ReportNum': 3, 'Depth': '0'};
      final canceled = {...original, 'ReportNum': 4, 'isCancel': true};
      await both(original);
      await both(original);
      await Future<void>.delayed(const Duration(milliseconds: 32));
      await WidgetsBinding.instance.endOfFrame;
      if ((card.currentWidget as UnifiedAlertCard?)?.event.eventId !=
          original['ID'].toString()) {
        throw StateError('Real card not produced by raw Wolfx Worker');
      }
      await both(two);
      await both(three);
      await both(two);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      if (oldEffects.join(',') != rustEffects.join(',') ||
          rustEffects.join(',') != '第1報:false,第3報:true') {
        throw StateError(
          'CWA cooldown/late order mismatch: $oldEffects vs $rustEffects',
        );
      }
      await both(canceled);
      if (oldEffects.join(',') != rustEffects.join(',') ||
          !rustEffects.contains('第4報:true')) {
        throw StateError(
          'CWA cancellation mismatch: $oldEffects vs $rustEffects',
        );
      }
      final pending = deliver('{"type":"heartbeat"}')
          .then((_) => false, onError: (Object _) => true);
      runtime.disconnect();
      if (!await pending || sent.length != 1) {
        throw StateError('Stopped Wolfx transport replied to an old heartbeat');
      }
    } finally {
      old.dispose();
      overlay?.remove();
      await WidgetsBinding.instance.endOfFrame;
      await bound?.close();
      tts.enabled = oldTts;
      sound.enabled = oldSound;
    }
  }

  Future<void> _verifyPhysicalWolfx() async {
    final addr = await http.get(Uri.base.resolve('rq-lab-wolfx-address'));
    final port = (jsonDecode(addr.body) as Map)['port'] as int;
    final response = await http.get(Uri.base.resolve('rq_lab_cwa.json'));
    final command = (jsonDecode(response.body) as Map)['command'] as Map;
    final fixture = Map<String, Object?>.from(command['context'] as Map);
    final wall = DateTime.fromMicrosecondsSinceEpoch(
      fixture['nowUs'] as int,
      isUtc: true,
    );
    List<Uri> urls(String name) => [
      for (var n = 0; n < 3; n++)
        Uri(scheme: 'ws', host: '127.0.0.1', port: port, path: '/$name/$n'),
    ];
    final tts = TtsService();
    final sound = SoundEffectService();
    final oldTts = tts.enabled;
    final oldSound = sound.enabled;
    tts.enabled = false;
    sound.enabled = false;

    Future<void> until(
      String name,
      bool Function() seen, {
      int seconds = 9,
    }) async {
      final elapsed = Stopwatch()..start();
      while (!seen()) {
        if (elapsed.elapsed > Duration(seconds: seconds))
          throw StateError('Wolfx missing $name');
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
    }

    Future<List<Object?>> exercise(
      String label,
      QuakeProvider provider,
      Future<void> Function() start,
      Future<void> Function() stop,
    ) async {
      final captured = <Object?>[];
      void capture() {
        final event = provider.unifiedEvents.single;
        captured.add([
          event.eventId,
          event.reportNumText,
          event.hypocenter,
          event.isCanceled,
          event.depth,
        ]);
      }

      bool report(String ordinal) =>
          provider.unifiedEvents.firstOrNull?.reportNumText == ordinal;
      await start();
      await until('$label first retained wire', () => report('第1報'));
      capture();
      await until('$label reconnect second revision', () => report('第2報'));
      // The second physical connection stays up into the second subscription
      // cycle. The Node harness separately checks the server-side real trace.
      await Future<void>.delayed(const Duration(milliseconds: 10000));
      if (!report('第2報'))
        throw StateError('Wolfx late #1 overwrote #2: $label');
      capture();
      await stop();
      await until(
        '$label stopped source',
        () => provider.sourceStatuses['Wolfx'] == SourceStatus.disconnected,
      );
      await Future<void>.delayed(const Duration(milliseconds: 3350));
      if (provider.sourceStatuses['Wolfx'] != SourceStatus.disconnected) {
        throw StateError('Wolfx manual stop armed a retry: $label');
      }
      await start();
      await until(
        '$label restart retained endpoint/cancel',
        () => report('第3報'),
      );
      capture();
      if (provider.unifiedEvents.single.isCanceled != true) {
        throw StateError('Wolfx restart did not carry cancel: $label');
      }
      await stop();
      return captured;
    }

    try {
      SharedPreferences.setMockInitialValues({});
      final old = QuakeProvider(
        startCatalogServices: false,
        nativeUnifiedEvents: false,
        rustEewVoiceReports: false,
        rustEewCountdown: false,
        eewClock: () => wall,
        displayNow: () => wall,
      );
      late final List<Object?> baseline;
      final source = WolfxService.loopbackForTest(urls('old'));
      final sub = source.onUnifiedEvent.listen(old.handleUnifiedEventForTest);
      source.onStatusChanged = (state) =>
          old.updateSourceStatus('Wolfx', state);
      try {
        await old.eewHistoryReadyForTest;
        baseline = await exercise(
          'old',
          old,
          () async => source.connect(),
          () async => source.disconnect(),
        );
      } finally {
        await sub.cancel();
        source.dispose();
        old.dispose();
      }

      SharedPreferences.setMockInitialValues({});
      final current = await WebRustProviderRuntime.open(
        prefs: await SharedPreferences.getInstance(),
        fixtureContext: () => fixture,
        hosts: WebRustProviderHosts(
          event: (_, _) {},
          obsLifecycle: (_, _) {},
          recorder: (_) {},
          abort: () {},
        ),
      );
      try {
        final actual = await exercise(
          'rust',
          current.provider,
          () => current.startWolfxLoopback(urls('rust')),
          current.stopWolfxSocket,
        );
        if (jsonEncode(actual) != jsonEncode(baseline)) {
          throw StateError(
            'Physical Wolfx Provider baseline differs: $baseline versus $actual',
          );
        }
      } finally {
        await current.close();
      }
    } finally {
      tts.enabled = oldTts;
      sound.enabled = oldSound;
    }
  }

  Future<void> _verifyPhysicalMixedWolfx({bool cenc = false}) async {
    final addr = await http.get(Uri.base.resolve('rq-lab-wolfx-address'));
    final port = (jsonDecode(addr.body) as Map)['port'] as int;
    final wall = cenc
        ? DateTime.utc(2026, 11, 21, 10, 45, 58)
        : DateTime.utc(2026, 10, 13, 2, 28, 12);
    final alternate = cenc ? 'ceaEew' : 'jmaEew';
    final expectedId = cenc ? '202611211845.0001' : '20261013112730';
    final expectedFirst = cenc ? '第1報' : '第4報（最終）';
    final fixture = <String, Object?>{
      'nowUs': wall.microsecondsSinceEpoch,
      'sourceNowUs': wall.microsecondsSinceEpoch,
      'eewNowUs': wall.microsecondsSinceEpoch,
      'nowIso': wall.toIso8601String(),
      'historyLoaded': true,
    };
    List<Uri> urls(String lane) => [
      for (var n = 0; n < 3; n++)
        Uri(scheme: 'ws', host: '127.0.0.1', port: port, path: '/$lane/$n'),
    ];

    Future<void> waitFor(String which, bool Function() pass) async {
      final time = Stopwatch()..start();
      while (!pass()) {
        if (time.elapsed > const Duration(seconds: 8)) {
          throw StateError('Missing mixed Wolfx step: $which');
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }

    UnifiedQuakeData? read(QuakeProvider provider, String source) => provider
        .unifiedEvents
        .where((event) => event.source == source)
        .firstOrNull;
    List<Object?> snapshot(UnifiedQuakeData e) => [
      e.source,
      e.eventId,
      e.apiTypeLabel,
      e.reportNumText,
      e.titleText,
      e.hypocenter,
      e.isWarn,
      e.isFinal,
      e.isCanceled,
      e.isAssumption,
      e.maxIntensity,
      e.className,
      e.depth,
      e.depthText,
      e.magnitude,
      e.lat,
      e.lng,
      e.originTime?.toIso8601String(),
      e.reportTime?.toIso8601String(),
      e.warnArea,
    ];

    Future<List<List<Object?>>> comparePath(
      QuakeProvider provider,
      Future<void> Function() start,
      String lane,
    ) async {
      final card = GlobalKey();
      if (!mounted) throw StateError('Mixed Wolfx page already closed');
      final overlay = OverlayEntry(
        builder: (_) => ChangeNotifierProvider<QuakeProvider>.value(
          value: provider,
          child: Consumer<QuakeProvider>(
            builder: (_, value, _) {
              final jma = read(value, alternate);
              return Material(
                child: jma == null
                    ? const SizedBox.shrink()
                    : UnifiedAlertCard(key: card, event: jma),
              );
            },
          ),
        ),
      );
      Overlay.of(context).insert(overlay);
      try {
        await start();
        await waitFor('$lane CWA', () => read(provider, 'cwaEew') != null);
        if (read(provider, alternate) != null) {
          throw StateError(
            '$lane disabled $alternate became visible beside CWA',
          );
        }
        final cwa = snapshot(read(provider, 'cwaEew')!);
        await provider.setEewChannelEnabled(alternate, true, persist: false);
        await waitFor(
          '$lane original $alternate and CWA in same Provider',
          () => read(provider, alternate)?.reportNumText == expectedFirst,
        );
        await waitFor(
          '$lane mounted original $alternate card',
          () =>
              (card.currentWidget as UnifiedAlertCard?)?.event.eventId ==
              expectedId,
        );
        final firstAlternative = snapshot(read(provider, alternate)!);
        await waitFor(
          '$lane final step for $alternate',
          () => cenc
              ? read(provider, alternate)?.reportNumText == '第2報'
              : read(provider, alternate)?.isCanceled == true,
        );
        final last = read(provider, alternate)!;
        if (cenc &&
            (last.isCanceled ||
                last.reportTime != null ||
                last.eventId != expectedId ||
                last.maxIntensity != '6.5')) {
          throw StateError('$lane changed CENC old raw semantics');
        }
        if (provider.unifiedEvents.length != 2 ||
            jsonEncode(snapshot(read(provider, 'cwaEew')!)) !=
                jsonEncode(cwa) ||
            provider.eewHistory.any(
              (row) =>
                  row.eventId == 'training-fixture' ||
                  row.eventId == 'malformed-fixture',
            )) {
          throw StateError(
            '$lane duplicate/training/invalid $alternate disturbed CWA',
          );
        }
        return [cwa, firstAlternative, snapshot(last)];
      } finally {
        overlay.remove();
        await WidgetsBinding.instance.endOfFrame;
      }
    }

    final tts = TtsService(), sound = SoundEffectService();
    final oldTts = tts.enabled, oldSound = sound.enabled;
    tts.enabled = false;
    sound.enabled = false;
    try {
      SharedPreferences.setMockInitialValues({
        'eew_channel_enabled_$alternate': false,
      });
      final old = QuakeProvider(
        startCatalogServices: false,
        nativeUnifiedEvents: false,
        rustEewVoiceReports: false,
        rustEewCountdown: false,
        eewClock: () => wall,
        displayNow: () => wall,
      );
      final service = WolfxService.loopbackForTest(
        urls(cenc ? 'old-cenc' : 'old-mixed'),
      );
      final sub = service.onUnifiedEvent.listen(old.handleUnifiedEventForTest);
      final oldEffects = <String>[];
      old.onUnifiedEventNotified = (e, _) =>
          oldEffects.add('${e.source}:${e.reportNumText}');
      late final List<List<Object?>> oracle;
      try {
        await old.eewHistoryReadyForTest;
        await old.setEewChannelEnabled(alternate, false, persist: false);
        oracle = await comparePath(old, () async => service.connect(), 'old');
      } finally {
        await sub.cancel();
        service.dispose();
        old.dispose();
      }
      SharedPreferences.setMockInitialValues({
        'eew_channel_enabled_$alternate': false,
      });
      final rustEffects = <String>[];
      final runtime = await WebRustProviderRuntime.open(
        prefs: await SharedPreferences.getInstance(),
        fixtureContext: () => fixture,
        hosts: WebRustProviderHosts(
          event: (e, _) => rustEffects.add('${e.source}:${e.reportNumText}'),
          obsLifecycle: (_, _) {},
          recorder: (_) {},
          abort: () {},
        ),
      );
      try {
        final actual = await comparePath(
          runtime.provider,
          () => runtime.startWolfxLoopback(
            urls(cenc ? 'rust-cenc' : 'rust-mixed'),
          ),
          'rust',
        );
        if (jsonEncode(actual) != jsonEncode(oracle) ||
            oldEffects.join(',') != rustEffects.join(',') ||
            rustEffects.where((e) => e.startsWith('$alternate:')).length != 2) {
          throw StateError(
            'Mixed raw Wolfx differs: $oracle $oldEffects vs $actual $rustEffects',
          );
        }
        await runtime.stopWolfxSocket();
      } finally {
        await runtime.close();
      }
    } finally {
      tts.enabled = oldTts;
      sound.enabled = oldSound;
    }
  }

  Future<void> _checkProviderAdmission(
    UnifiedQuakeData report,
    Map<String, Object?> fixtureContext,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final tts = TtsService();
    final sound = SoundEffectService();
    final oldTts = tts.enabled;
    final oldSound = sound.enabled;
    tts.enabled = false;
    sound.enabled = false;
    final moment = DateTime.fromMicrosecondsSinceEpoch(
      fixtureContext['eewNowUs'] as int,
      isUtc: true,
    );
    final legacy = QuakeProvider(
      startCatalogServices: false,
      nativeUnifiedEvents: false,
      rustEewVoiceReports: false,
      rustEewCountdown: false,
      eewClock: () => moment,
    );
    final effectsOld = <String>[];
    final rustObs = <String>[];
    final quiet = report.copyWith(reportNumText: '第5報', isFinal: false);
    final update = report.copyWith(reportNumText: '第6報', isFinal: false);
    final cancel = report.copyWith(reportNumText: '第7報', isCanceled: true);
    String obs(UnifiedQuakeData event, ObsUnifiedEventPhase phase) =>
        '${phase.name}|${event.eventId}|${event.reportNumText}';
    String intent(UnifiedQuakeData event, bool isUpdate) =>
        '${event.eventId}|${event.reportNumText}|$isUpdate';
    String? message(QuakeProvider provider) {
      final selected = provider.currentUnifiedEvent;
      if (selected == null) return null;
      final row = provider.unifiedToQuakeMessageForTest(selected);
      return jsonEncode([
        row.eventId,
        row.source.name,
        row.reportNumText,
        row.maxIntensity,
        row.jmaShindo,
        row.infoTypeName,
        row.reviewType,
        row.isCanceled,
      ]);
    }

    try {
      await legacy.eewHistoryReadyForTest;
      legacy.onUnifiedEventNotified = (event, isUpdate) =>
          effectsOld.add(intent(event, isUpdate));
      legacy.handleUnifiedEventForTest(report);
      legacy.handleUnifiedEventForTest(report);
      final viewOld = legacy.unifiedEvents
          .map((row) => intent(row, false))
          .toList();
      final messageOld = message(legacy);
      legacy.dispose();

      QuakeProvider? bound;
      final effectsNew = <String>[];
      const checkpointKey = 'background_accepted_eew_report_nums';
      const marker = 'web-provider-checkpoint|4|1791858491000';
      var exports = 0;
      var clock = 0;
      final pending = <Future<void>>[];
      late final WebRustEventOwner owner;
      owner = WebRustEventOwner(
        onBatch: (_) {},
        onError: (error) => throw StateError('Provider owner error: $error'),
        onUnifiedBatch: (batch, pool) {
          bound?.acceptIsolatedUnifiedBatch(
            batch,
            pool,
            effect: (event, isUpdate) =>
                effectsNew.add(intent(event, isUpdate)),
            obsLifecycle: (event, phase) => rustObs.add(obs(event, phase)),
            exportPreferences: () async {
              exports++;
              return (await owner.exportPreferenceRows()).rows;
            },
          );
        },
      );
      try {
        await owner.request({'kind': 'start', 'manualClock': true});
        final rust = QuakeProvider(
          startCatalogServices: false,
          nativeUnifiedEvents: false,
          rustEewVoiceReports: false,
          rustEewCountdown: false,
          eewClock: () => moment,
          isolatedHistoryRestore: (restored, live, context) =>
              owner.restoreStartupHistory(restored, live, {
                ...context,
                ...fixtureContext,
              }, clockUs: 0),
          isolatedUnifiedSubmit:
              (
                event,
                context, {
                required alreadyAccepted,
                required suppressEffects,
              }) {
                final sent = owner.admitUnified(
                  event,
                  {...context, ...fixtureContext},
                  clockUs: clock,
                  alreadyAccepted: alreadyAccepted,
                  suppressEffects: suppressEffects,
                );
                pending.add(sent);
                return sent;
              },
        );
        bound = rust;
        try {
          await rust.eewHistoryReadyForTest;
          await owner.readyUnified(clockUs: 0);
          rust.onUnifiedEventNotified = (_, _) =>
              throw StateError('Rust session ran legacy effects');
          rust.handleUnifiedEventForTest(report);
          rust.handleUnifiedEventForTest(report);
          await Future.wait(pending);
          if (rust.eewHistory.length != 1 ||
              rust.eewHistory.single.reports.length != 1) {
            throw StateError('Rust history intent lost or duplicated a report');
          }
          await owner.importPreferenceRows({
            checkpointKey: [marker],
          }, clockUs: 0);
          await owner.request({'kind': 'pulse', 'clockUs': 249999});
          if (exports != 0)
            throw StateError('Checkpoint ran outside Rust deadline');
          await owner.request({'kind': 'pulse', 'clockUs': 250000});
          await rust.isolatedUnifiedStorageForTest;
          final prefs = await SharedPreferences.getInstance();
          if (exports != 1 ||
              !(prefs.getStringList(checkpointKey)?.contains(marker) ??
                  false)) {
            throw StateError(
              'Rust checkpoint failed, lost preference row or double wrote',
            );
          }
          final viewNew = rust.unifiedEvents
              .map((row) => intent(row, false))
              .toList();
          if (pending.length != 2 ||
              viewOld.length != 1 ||
              effectsOld.length != 1 ||
              viewOld.join(',') != viewNew.join(',') ||
              effectsOld.join(',') != effectsNew.join(',') ||
              messageOld == null ||
              messageOld != message(rust)) {
            throw StateError(
              'Provider A/B mismatch: old views/effects $viewOld $effectsOld; '
              'Rust views/effects $viewNew $effectsNew; messages $messageOld / ${message(rust)}',
            );
          }
          clock = 250000;
          rust.handleUnifiedEventForTest(quiet, suppressEffects: true);
          rust.handleUnifiedEventForTest(update);
          rust.handleUnifiedEventForTest(cancel);
          await Future.wait(pending);
          await owner.request({
            'kind': 'command',
            'clockUs': clock,
            'command': {
              'op': 'dismiss',
              'key': owner.activeViews.values.single.key,
            },
          });
          if (owner.activeViews.isNotEmpty || rust.unifiedEvents.isNotEmpty) {
            throw StateError(
              'Dismissing the Rust event left active Provider state',
            );
          }
        } finally {
          rust.dispose();
        }
      } finally {
        await owner.request({'kind': 'stop'});
        owner.dispose();
      }
      final reopened = WebRustEventOwner(
        onBatch: (_) {},
        onError: (e) => throw e,
      );
      try {
        await reopened.request({'kind': 'start', 'manualClock': true});
        final prefs = await SharedPreferences.getInstance();
        await reopened.importPreferenceRows({
          checkpointKey: prefs.getStringList(checkpointKey)!,
        }, clockUs: 0);
        final restored = QuakeProvider(
          startCatalogServices: false,
          nativeUnifiedEvents: false,
          rustEewVoiceReports: false,
          rustEewCountdown: false,
          eewClock: () => moment,
          isolatedHistoryRestore: (saved, live, context) =>
              reopened.restoreStartupHistory(saved, live, {
                ...context,
                ...fixtureContext,
              }, clockUs: 0),
          isolatedUnifiedSubmit:
              (_, _, {required alreadyAccepted, required suppressEffects}) =>
                  throw StateError(
                    'The reopened fixture does not have live input',
                  ),
        );
        try {
          await restored.eewHistoryReadyForTest;
          final rows = (await reopened.exportPreferenceRows()).rows;
          if (restored.eewHistory.length != 1 ||
              restored.eewHistory.single.reports.length != 1 ||
              restored.eewHistory.single.latest.eventId != report.eventId ||
              !(rows[checkpointKey]?.contains(marker) ?? false)) {
            throw StateError(
              'Real Provider did not re-open its Rust checkpoint',
            );
          }
        } finally {
          restored.dispose();
        }
      } finally {
        await reopened.request({'kind': 'stop'});
        reopened.dispose();
      }
      SharedPreferences.setMockInitialValues({});
      final oldObs = <String>[];
      final oldObsListener = ObsAutomationInputService().events.listen((event) {
        if (event.unifiedEvent case final unified?) {
          oldObs.add(obs(unified, event.unifiedPhase!));
        }
      });
      final legacyObs = QuakeProvider(
        startCatalogServices: false,
        nativeUnifiedEvents: false,
        rustEewVoiceReports: false,
        rustEewCountdown: false,
        eewClock: () => moment,
      );
      try {
        await legacyObs.eewHistoryReadyForTest;
        legacyObs.handleUnifiedEventForTest(report);
        legacyObs.handleUnifiedEventForTest(report);
        legacyObs.handleUnifiedEventForTest(quiet, suppressEffects: true);
        legacyObs.handleUnifiedEventForTest(update);
        legacyObs.handleUnifiedEventForTest(cancel);
        legacyObs.dismissUnifiedEventForTest(legacyObs.currentUnifiedEvent!);
        await Future<void>.delayed(Duration.zero);
      } finally {
        await oldObsListener.cancel();
        legacyObs.dispose();
      }
      const expected = 'added,updated,canceled,removed';
      if (oldObs.map((event) => event.split('|').first).join(',') != expected ||
          oldObs.join(',') != rustObs.join(',')) {
        throw StateError('OBS intent A/B mismatch: $oldObs / $rustObs');
      }
    } finally {
      tts.enabled = oldTts;
      sound.enabled = oldSound;
    }
  }

  Future<void> _verifyLpgmIngress() async {
    final response = await http.get(Uri.base.resolve('rq_lab_vxse62.xml'));
    if (response.statusCode != 200) throw StateError('Missing VXSE62 fixture');
    final source = JmaLpgmService();
    final JmaLpgmBulletin captured;
    try {
      captured = source.parseDetailForTesting(response.body)!;
    } finally {
      source.dispose();
    }
    // The old direct entry checks wall UTC. Rebase all times by the same
    // delta; retain the original observation detail and offset intervals.
    final now = DateTime.now().toUtc();
    final shift = now.difference(captured.freshnessTime!.toUtc());
    final original = captured.toMap();
    JmaLpgmBulletin shifted(Map<String, Object?> fields, {int seconds = 0}) {
      return JmaLpgmBulletin.fromMap({
        ...original,
        for (final key in ['originTime', 'reportTime', 'publishedAt'])
          if (original[key] case final String iso)
            key: DateTime.parse(iso)
                .add(shift)
                .add(Duration(seconds: seconds))
                .toIso8601String(),
        ...fields,
      });
    }

    final full = shifted({});
    final stale = QuakeEventAdapter.jmaLpgmToUnified(
      shifted({'infoType': '取消'}, seconds: -15),
    ).copyWith(apiTypeLabel: 'Wolfx');
    final fresh = QuakeEventAdapter.jmaLpgmToUnified(
      shifted({'infoType': '取消'}, seconds: 5),
    ).copyWith(apiTypeLabel: 'Wolfx');
    SharedPreferences.setMockInitialValues({});
    final tts = TtsService();
    final sound = SoundEffectService();
    final oldTts = tts.enabled;
    final oldSound = sound.enabled;
    tts.enabled = false;
    sound.enabled = false;
    final old = QuakeProvider(
      startCatalogServices: false,
      nativeUnifiedEvents: false,
      rustEewCountdown: false,
      rustEewVoiceReports: false,
      eewClock: () => now,
    );
    try {
      final legacy = <int>[];
      await old.eewHistoryReadyForTest;
      old.acceptJmaLpgm(full);
      legacy.add(old.unifiedEvents.length);
      old.handleUnifiedEventForTest(stale, suppressEffects: true);
      legacy.add(old.unifiedEvents.length);
      old.handleUnifiedEventForTest(fresh, suppressEffects: true);
      legacy.add(old.unifiedEvents.length);
      old.dispose();

      QuakeProvider? bound;
      final writes = <Future<void>>[];
      // Testing app input only. Neither OBS nor the real alert host is bound.
      final owner = WebRustEventOwner(
        onBatch: (_) {},
        onError: (error) => throw error,
        onUnifiedBatch: (batch, pool) =>
            bound?.acceptIsolatedUnifiedBatch(batch, pool, effect: (_, _) {}),
      );
      try {
        await owner.request({'kind': 'start', 'manualClock': true});
        Future<void> queue(Future<void> write) {
          writes.add(write);
          return write;
        }

        final provider = QuakeProvider(
          startCatalogServices: false,
          nativeUnifiedEvents: false,
          rustEewCountdown: false,
          rustEewVoiceReports: false,
          eewClock: () => now,
          isolatedHistoryRestore: (saved, live, context) =>
              owner.restoreStartupHistory(saved, live, context, clockUs: 0),
          isolatedUnifiedSubmit:
              (
                event,
                context, {
                required alreadyAccepted,
                required suppressEffects,
              }) => queue(
                owner.admitUnified(
                  event,
                  context,
                  clockUs: 0,
                  alreadyAccepted: alreadyAccepted,
                  suppressEffects: suppressEffects,
                ),
              ),
          isolatedLpgmControl: (direct, clear, context) => queue(
            direct == null
                ? owner.clearJmaLpgm(clear!, clockUs: 0)
                : owner.admitUnified(
                    direct,
                    context,
                    clockUs: 0,
                    lpgmDirect: true,
                  ),
          ),
        );
        bound = provider;
        try {
          await provider.eewHistoryReadyForTest;
          await owner.readyUnified(clockUs: 0);
          final actual = <int>[];
          provider.acceptJmaLpgm(full);
          await writes.last;
          actual.add(provider.unifiedEvents.length);
          if (provider.currentUnifiedEvent?.jmaLpgmBulletin?.stations.length !=
                  full.stations.length ||
              full.stations.isEmpty)
            throw StateError('Lost the saved station detail');
          provider.handleUnifiedEventForTest(stale, suppressEffects: true);
          await writes.last;
          actual.add(provider.unifiedEvents.length);
          provider.handleUnifiedEventForTest(fresh, suppressEffects: true);
          await writes.last;
          actual.add(provider.unifiedEvents.length);
          if (legacy.join(',') != '1,1,0' ||
              actual.join(',') != legacy.join(',')) {
            throw StateError(
              'LPGM stale/fresh cancellation A/B mismatch: $legacy / $actual',
            );
          }
        } finally {
          provider.dispose();
        }
      } finally {
        await owner.request({'kind': 'stop'});
        owner.dispose();
      }
    } finally {
      tts.enabled = oldTts;
      sound.enabled = oldSound;
    }
  }

  Future<void> _verifyRecorder(UnifiedQuakeData jma) async {
    final response = await http.get(Uri.base.resolve('rq_lab_cwa.json'));
    if (response.statusCode != 200) throw StateError('Missing saved CWA input');
    final cwaFrame = (jsonDecode(response.body) as Map)['command'] as Map;
    final cwa = UnifiedQuakeData.fromMap(
      (cwaFrame['event'] as Map).cast<String, dynamic>(),
    );
    final now = DateTime.now();
    // Rebase the independently saved events to one offline test clock so
    // they overlap; keep source IDs, coordinates, and report bodies unchanged.
    UnifiedQuakeData rebase(UnifiedQuakeData event) {
      // The adapter contract stores source-wall components without a zone;
      // an absolute clock in that field would make JMA stale in UTC+08.
      final wall = now.toUtc().add(Duration(hours: event.timeZone));
      final stamp = DateTime(
        wall.year,
        wall.month,
        wall.day,
        wall.hour,
        wall.minute,
        wall.second,
        wall.millisecond,
        wall.microsecond,
      );
      return event.copyWith(
        originTime: stamp.subtract(const Duration(seconds: 5)),
        reportTime: stamp,
        arrivedAt: now,
      );
    }

    final first = rebase(jma);
    final second = rebase(cwa);
    final legacy = <String>[];
    final fresh = <String>[];
    String labels(Iterable<String> keys) =>
        (keys.toSet().toList()..sort()).join(',');
    String record(bool active, Iterable<String> keys) =>
        '$active:${labels(keys)}';
    Future<void> legacyRun({required bool closeActive}) async {
      SharedPreferences.setMockInitialValues({});
      final provider = QuakeProvider(
        startCatalogServices: false,
        nativeUnifiedEvents: false,
        rustEewCountdown: false,
        rustEewVoiceReports: false,
        eewClock: () => now,
      );
      provider.stationHistoryRecordingReceiverForTest = (active, groups) {
        legacy.add(
          record(
            active,
            groups.map((g) {
              final row = g['latest'] as Map;
              return '${row['source']}|${row['eventId']}';
            }),
          ),
        );
      };
      try {
        await provider.eewHistoryReadyForTest;
        provider.handleUnifiedEventForTest(first, suppressEffects: true);
        provider.handleUnifiedEventForTest(first, suppressEffects: true);
        if (!closeActive) {
          provider.handleUnifiedEventForTest(second, suppressEffects: true);
          if (provider.unifiedEvents.length != 2) {
            throw StateError(
              'Legacy overlap fixture rejected: ${provider.unifiedEvents.map((e) => e.source).toList()}',
            );
          }
          provider.dismissUnifiedEventForTest(
            provider.unifiedEvents.firstWhere((e) => e.source == first.source),
          );
          provider.dismissUnifiedEventForTest(provider.unifiedEvents.single);
        }
      } finally {
        provider.dispose();
      }
    }

    Future<void> rustRun({required bool closeActive}) async {
      SharedPreferences.setMockInitialValues({});
      QuakeProvider? bound;
      void consume(WebStationRecorderIntent intent) {
        fresh.add(
          record(
            intent.phase != WebStationRecorderPhase.stop,
            intent.seeds.map((seed) => '${seed.source}|${seed.eventId}'),
          ),
        );
      }

      final owner = WebRustEventOwner(
        onBatch: (_) {},
        onError: (error) => throw error,
        onRecorderStopped: consume,
        onUnifiedBatch: (batch, pool) => bound?.acceptIsolatedUnifiedBatch(
          batch,
          pool,
          effect: (_, _) {},
          recorder: consume,
        ),
      );
      await owner.request({'kind': 'start', 'manualClock': true});
      final pending = <Future<void>>[];
      final provider = QuakeProvider(
        startCatalogServices: false,
        nativeUnifiedEvents: false,
        rustEewCountdown: false,
        rustEewVoiceReports: false,
        eewClock: () => now,
        isolatedHistoryRestore: (restored, live, context) =>
            owner.restoreStartupHistory(restored, live, context, clockUs: 0),
        isolatedUnifiedSubmit:
            (
              event,
              context, {
              required alreadyAccepted,
              required suppressEffects,
            }) {
              final submitted = owner.admitUnified(
                event,
                context,
                clockUs: 0,
                alreadyAccepted: alreadyAccepted,
                suppressEffects: suppressEffects,
              );
              pending.add(submitted);
              return submitted;
            },
      );
      bound = provider;
      try {
        await provider.eewHistoryReadyForTest;
        await owner.readyUnified(clockUs: 0);
        provider.handleUnifiedEventForTest(first, suppressEffects: true);
        provider.handleUnifiedEventForTest(first, suppressEffects: true);
        if (!closeActive)
          provider.handleUnifiedEventForTest(second, suppressEffects: true);
        await Future.wait(pending);
        if (!closeActive) {
          final firstKey = owner.activeViews.values
              .firstWhere((e) => e.source == first.source)
              .key;
          await owner.request({
            'kind': 'command',
            'clockUs': 0,
            'command': {'op': 'dismiss', 'key': firstKey},
          });
          if (provider.unifiedEvents.single.source != second.source ||
              provider.eewHistory
                      .firstWhere((g) => g.latest.source == first.source)
                      .captureEndedAt ==
                  null ||
              provider.eewHistory
                      .firstWhere((g) => g.latest.source == second.source)
                      .captureEndedAt !=
                  null) {
            throw StateError(
              'Removal closed a different source or lost its matching history',
            );
          }
          await owner.request({'kind': 'pulse', 'clockUs': 900000000});
          if (provider.unifiedEvents.isNotEmpty ||
              provider.eewHistory.any((g) => g.captureEndedAt == null)) {
            throw StateError(
              'Natural expiration did not release all ended groups',
            );
          }
        }
        final closed = await owner.request({'kind': 'stop'});
        if ((closed['recorderIntent'] != null) != closeActive) {
          throw StateError('Close did not release exactly one live recorder');
        }
        var rejected = false;
        try {
          await owner.request({'kind': 'stop'});
        } on StateError {
          rejected = true;
        }
        if (!rejected) throw StateError('Repeated close was not rejected');
      } finally {
        provider.dispose();
        owner.dispose();
      }
    }

    final oldVoice = TtsService().enabled;
    final oldSound = SoundEffectService().enabled;
    TtsService().enabled = false;
    SoundEffectService().enabled = false;
    try {
      for (final closeActive in [false, true]) {
        await legacyRun(closeActive: closeActive);
        await rustRun(closeActive: closeActive);
      }
      final expected = [
        record(true, ['${first.source}|${first.eventId}']),
        record(true, [
          '${first.source}|${first.eventId}',
          '${second.source}|${second.eventId}',
        ]),
        record(true, ['${second.source}|${second.eventId}']),
        record(false, []),
        record(true, ['${first.source}|${first.eventId}']),
        record(false, []),
      ];
      if (legacy.join(';') != expected.join(';') ||
          fresh.join(';') != legacy.join(';')) {
        throw StateError(
          'Recorder lifecycle A/B mismatch: $legacy / $fresh; expected $expected',
        );
      }
    } finally {
      TtsService().enabled = oldVoice;
      SoundEffectService().enabled = oldSound;
    }
  }

  Future<void> _verifyStationArchive(
    UnifiedQuakeData original,
    Map<String, Object?> fixtureContext,
  ) async {
    final response = await http.get(
      Uri.base.resolve('rq_lab_palert_frame.json'),
    );
    if (response.statusCode != 200)
      throw StateError('Missing archived P-Alert frame');
    final saved = StationHistoryFrame.fromMap(jsonDecode(response.body) as Map);
    if (saved.originalJson == null)
      throw StateError('Fixture lost original P-Alert JSON');
    final moment = DateTime.fromMicrosecondsSinceEpoch(
      fixtureContext['nowUs'] as int,
      isUtc: true,
    );
    final event = original.copyWith(arrivedAt: moment);
    final boundary = moment.subtract(const Duration(minutes: 3));
    StationHistoryFrame frameAt(DateTime at) => StationHistoryFrame(
      receivedAt: at,
      snapshot: saved.snapshot,
      originalJson: saved.originalJson,
    );
    final expected = frameAt(boundary);
    SharedPreferences.setMockInitialValues({});
    String? storagePrefix;
    late EewEventGroup persistedGroup;
    QuakeProvider? bound;
    late final WebRustEventOwner owner;
    owner = WebRustEventOwner(
      onBatch: (_) {},
      onError: (e) => throw e,
      onUnifiedBatch: (batch, pool) => bound?.acceptIsolatedUnifiedBatch(
        batch,
        pool,
        effect: (_, _) {},
        exportPreferences: () async =>
            (await owner.exportPreferenceRows()).rows,
      ),
    );
    await owner.request({'kind': 'start', 'manualClock': true});
    final pending = <Future<void>>[];
    final provider = QuakeProvider(
      startCatalogServices: false,
      nativeUnifiedEvents: false,
      rustEewCountdown: false,
      rustEewVoiceReports: false,
      eewClock: () => moment,
      isolatedHistoryRestore: (restored, live, context) =>
          owner.restoreStartupHistory(restored, live, {
            ...context,
            ...fixtureContext,
          }, clockUs: 0),
      isolatedStationArchiveSeed: (groups, prefix) {
        storagePrefix = prefix;
        return owner.seedStationArchive(groups, prefix, clockUs: 0);
      },
      isolatedUnifiedSubmit:
          (row, context, {required alreadyAccepted, required suppressEffects}) {
            final submit = owner.admitUnified(
              row,
              {...context, ...fixtureContext},
              clockUs: 0,
              alreadyAccepted: alreadyAccepted,
              suppressEffects: suppressEffects,
            );
            pending.add(submit);
            return submit;
          },
    );
    bound = provider;
    try {
      await provider.eewHistoryReadyForTest;
      await owner.readyUnified(clockUs: 0);
      final beforeLive = await owner.routeStationArchiveFrame(
        expected,
        enabled: true,
        clockUs: 0,
      );
      if (beforeLive.isNotEmpty)
        throw StateError('Frame archived with no live owner group');
      provider.handleUnifiedEventForTest(event, suppressEffects: true);
      await Future.wait(pending);
      final group = provider.eewHistory.single;
      if (!group.firstArrivedAt.isAtSameMomentAs(moment))
        throw StateError('Boundary fixture clock changed');
      final preset = boundary.add(const Duration(seconds: 1));
      await owner.seedStationArchive(
        [
          group.copyWith(
            storedStations: StoredStationHistory(
              archiveKeys: const [],
              frameKeys: [
                '${storagePrefix}_station_palert_${preset.microsecondsSinceEpoch}',
              ],
            ),
          ),
        ],
        storagePrefix!,
        clockUs: 0,
      );
      Future<int> feed(StationHistoryFrame frame, bool enabled) async {
        final groups = await owner.routeStationArchiveFrame(
          frame,
          enabled: enabled,
          clockUs: 0,
        );
        provider.acceptIsolatedStationArchiveFrame(frame, groups);
        return groups.length;
      }

      final admitted = [
        await feed(
          frameAt(boundary.subtract(const Duration(microseconds: 1))),
          true,
        ),
        await feed(expected, false),
        await feed(frameAt(preset), true),
        await feed(expected, true),
        await feed(expected, true),
      ];
      if (admitted.join(',') != '0,0,0,1,0') {
        throw StateError('Station archive admission mismatch: $admitted');
      }
      await owner.request({'kind': 'pulse', 'clockUs': 2000000});
      await provider.isolatedUnifiedStorageForTest;
      final store = EewHistoryStore(preferenceKey: storagePrefix!);
      final persisted = await store.restoreForStartup(
        await SharedPreferences.getInstance(),
      );
      final reopened = await store.loadStationFrames(persisted.single);
      persistedGroup = reopened;
      final result = jsonEncode(reopened.stationFrames.single.toMap());
      if (result != jsonEncode(expected.toMap())) {
        throw StateError(
          'Re-opened station archive changed snapshot or original JSON',
        );
      }
      final local = await http.post(
        Uri.base.resolve('rq-lab-station-readback'),
        headers: {'Content-Type': 'application/json'},
        body: result,
      );
      if (local.statusCode != 200 || utf8.decode(local.bodyBytes) != result) {
        throw StateError('Temporary station archive file did not round trip');
      }
    } finally {
      await owner.request({'kind': 'stop'});
      provider.dispose();
      owner.dispose();
    }

    final reopenedOwner = WebRustEventOwner(
      onBatch: (_) {},
      onError: (e) => throw e,
      onUnifiedBatch: (_, _) {},
    );
    try {
      await reopenedOwner.request({'kind': 'start', 'manualClock': true});
      final restored = await reopenedOwner.restoreStartupHistory(
        [persistedGroup],
        [],
        {...fixtureContext, 'historyKeepForever': true},
        clockUs: 0,
      );
      await reopenedOwner.seedStationArchive(
        restored,
        storagePrefix!,
        clockUs: 0,
      );
      await reopenedOwner.readyUnified(clockUs: 0);
      await reopenedOwner.admitUnified(
        event.copyWith(reportNumText: '第5報', isFinal: false),
        fixtureContext,
        clockUs: 0,
        suppressEffects: true,
      );
      final duplicate = await reopenedOwner.routeStationArchiveFrame(
        expected,
        enabled: true,
        clockUs: 0,
      );
      final newAt = frameAt(boundary.add(const Duration(seconds: 2)));
      final newTargets = await reopenedOwner.routeStationArchiveFrame(
        newAt,
        enabled: true,
        clockUs: 0,
      );
      if (reopenedOwner.activeViews.isEmpty ||
          duplicate.isNotEmpty ||
          newTargets.length != 1) {
        throw StateError(
          'Restart failed to deduplicate only the previously persisted frame',
        );
      }
    } finally {
      await reopenedOwner.request({'kind': 'stop'});
      reopenedOwner.dispose();
    }
  }

  Future<void> _stop() async {
    final owner = _owner;
    if (owner == null) return;
    _owner = null;
    try {
      await owner.request({'kind': 'stop'});
    } finally {
      owner.dispose();
    }
    _change(() {
      _waves = null;
      _tokens = const [];
      _status = '已停止';
    });
  }

  Future<void> _start() async {
    _change(() => _busy = true);
    try {
      await _open(await _fixture(), manual: false);
    } catch (error) {
      _change(() => _status = error.toString());
    } finally {
      _change(() => _busy = false);
    }
  }

  Future<void> _verifyHttpDetail({required String product}) async {
    Map<String, Object?> result;
    final clock = Stopwatch()..start();
    final full = product == 'VXSE53';
    final lpgm = product == 'VXSE62';
    final target = full
        ? '20261119200801'
        : lpgm
        ? '20261119022225'
        : '20261119093846';
    final captureReceipt = full || lpgm
        ? DateTime.utc(2026, 11, 18, 17, 32, 4)
        : DateTime.utc(2026, 11, 19, 0, 41, 2);
    DateTime now() => lpgm ? DateTime.now() : captureReceipt.add(clock.elapsed);
    final endpoint = Uri.base.resolve('rq-detail-old');
    final client = _LocalDetailClient(endpoint);
    final output = <UnifiedQuakeData>[];
    final rustEffects = <UnifiedQuakeData>[];
    final tts = TtsService(), sound = SoundEffectService();
    final oldTts = tts.enabled, oldSound = sound.enabled;
    tts.enabled = false;
    sound.enabled = false;
    final oldProvider = QuakeProvider(
      startCatalogServices: false,
      nativeUnifiedEvents: false,
      rustEewVoiceReports: false,
      rustEewCountdown: false,
      eewClock: now,
      displayNow: now,
    );
    bool selectedProduct(UnifiedQuakeData e) =>
        (e.sourcePayload?['report'] as Map?)?['product'] == product;
    UnifiedQuakeData? visible(QuakeProvider p) => p.unifiedEvents
        .where((e) => selectedProduct(e) && e.eventId == target)
        .firstOrNull;
    final card = GlobalKey();
    OverlayEntry? rendered;
    List<Object?> shape(UnifiedQuakeData e) => [
      e.source,
      e.origin,
      e.eventId,
      e.timeZone,
      e.titleText,
      e.reportNumText,
      e.maxIntensity,
      e.className,
      e.depthText,
      e.depth,
      e.magnitude,
      e.hypocenter,
      e.lat,
      e.lng,
      e.isCanceled,
      e.isSnapshot,
      e.useSourceTimeForExpiry,
      e.warnArea,
      e.originTime?.toIso8601String(),
      e.reportTime?.toIso8601String(),
    ];
    final old = WolfxJmaDetailFeed(
      client: client,
      now: now,
      onReport: (event) {
        output.add(event);
        if (selectedProduct(event))
          oldProvider.handleUnifiedEventForTest(event);
      },
    );
    WebRustProviderRuntime? alternate;

    Object? ordered(Object? value) {
      if (value is List) return value.map(ordered).toList();
      if (value is Map) {
        final keys = value.keys.cast<String>().toList()..sort();
        return {for (final key in keys) key: ordered(value[key])};
      }
      return value;
    }

    Future<void> waitFor(int target) async {
      final timer = Stopwatch()..start();
      while (true) {
        if (timer.elapsed > const Duration(seconds: 15)) {
          throw StateError('Missing physical HTTP poll $target');
        }
        final reply = await http.get(Uri.base.resolve('rq-detail-count'));
        final shape = jsonDecode(reply.body) as Map;
        if ((shape['old'] as int) >= target && (shape['rust'] as int) >= target)
          break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    try {
      await oldProvider.eewHistoryReadyForTest;
      final archived = await http.get(Uri.base.resolve('rq-detail-archived'));
      final oracle = old_detail.decodeWolfxJmaDetail(archived.bodyBytes);
      final runtime = alternate = await WebRustProviderRuntime.open(
        prefs: await SharedPreferences.getInstance(),
        fixtureContext: () => {
          'nowUs': DateTime.now().microsecondsSinceEpoch,
          'sourceNowUs': DateTime.now().microsecondsSinceEpoch,
          'eewNowUs': DateTime.now().microsecondsSinceEpoch,
          'nowIso': DateTime.now().toIso8601String(),
          'historyLoaded': true,
        },
        hosts: WebRustProviderHosts(
          event: (event, _) => rustEffects.add(event),
          obsLifecycle: (_, _) {},
          recorder: (_) {},
          abort: () {},
        ),
      );
      rendered = OverlayEntry(
        builder: (_) => ChangeNotifierProvider<QuakeProvider>.value(
          value: runtime.provider,
          child: Consumer<QuakeProvider>(
            builder: (_, value, _) {
              final event = visible(value);
              return Material(
                child: event == null
                    ? const SizedBox.shrink()
                    : UnifiedAlertCard(key: card, event: event),
              );
            },
          ),
        ),
      );
      Overlay.of(context).insert(rendered);
      UnifiedQuakeData? expectedManual;
      if (full) {
        final oracleClient = _LocalDetailClient(
          Uri.base.resolve('rq-detail-archived'),
        );
        final oracleFeed = WolfxJmaDetailFeed(client: oracleClient, now: now);
        try {
          expectedManual = (await oracleFeed.observedReports()).singleWhere(
            (e) => e.eventId == '20261119022225',
          );
        } finally {
          oracleFeed.dispose();
          oracleClient.close();
        }
      }
      final uri = Uri.base.resolve('rq-detail-rust');
      old.start();
      await runtime.startWolfxDetailLoopback(uri);
      await waitFor(1);
      QuakeMessage manualSummary(UnifiedQuakeData observed) => QuakeMessage(
        source: QuakeSourceType.wolfx,
        eventId: observed.eventId,
        location: observed.hypocenter,
        magnitude: observed.magnitude,
        depth: observed.depth,
        latitude: observed.lat!,
        longitude: observed.lng!,
        originTime: observed.originTime!,
        timeZone: 9,
      );
      if (full) {
        const officialId = '20261119022225';
        final joining = old.runningObservationSnapshot()!;
        // Start both clicks before the fixture releases the in-flight poll.
        runtime.provider.selectHistoryMapProducts(
          manualSummary(expectedManual!),
        );
        final oldRows = await joining;
        final joined = oldRows.singleWhere((e) => e.eventId == officialId);
        final deadline = Stopwatch()..start();
        while (runtime.provider.selectedInformationMapEvent?.warnArea !=
            joined.warnArea) {
          if (deadline.elapsed > const Duration(seconds: 4)) {
            throw StateError(
              'In-flight JMA manual lookup did not bind old observations',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        runtime.provider.selectHistoryMapProducts(null);
      }
      final oldStart = Stopwatch()..start();
      while (output.isEmpty) {
        if (oldStart.elapsed > const Duration(seconds: 3))
          throw StateError('Old detail feed produced no initial rows');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      Map<String, Object?> first;
      final start = Stopwatch()..start();
      do {
        first = await runtime.readWolfxDetailSelection();
        if (start.elapsed > const Duration(seconds: 3)) {
          throw StateError('Rust original HTTP body did not parse');
        }
        if (first['hasSnapshot'] != true) {
          await Future<void>.delayed(const Duration(milliseconds: 75));
        }
      } while (first['hasSnapshot'] != true);
      final firstBody = jsonEncode(ordered(first['body']));
      if (firstBody != jsonEncode(ordered(oracle)) || first['fresh'] != true) {
        throw StateError(
          'Rust product selection differs from old portable decoder',
        );
      }
      final actualEvents = output
          .where((e) => e.eventId == '20261119022225')
          .toList();
      if (full &&
          (!actualEvents.any((e) => e.source == 'jmaEqlist') ||
              actualEvents
                      .singleWhere((e) => e.isJmaLpgm)
                      .jmaLpgmBulletin
                      ?.stations
                      .length !=
                  5)) {
        throw StateError(
          'Actual old feed did not emit expected JMA/VXSE62 oracle',
        );
      }
      final watch = Stopwatch()..start();
      while (visible(oldProvider) == null ||
          (card.currentWidget as UnifiedAlertCard?) == null) {
        if (watch.elapsed > const Duration(seconds: 4)) {
          throw StateError(
            'Expected $product on both Providers: old='
            '${oldProvider.unifiedEvents.map((e) => e.eventId).toList()} '
            'Rust=${runtime.provider.unifiedEvents.map((e) => e.eventId).toList()}',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      final oldCard = shape(visible(oldProvider)!);
      final newCard = shape((card.currentWidget as UnifiedAlertCard).event);
      if (jsonEncode(oldCard) != jsonEncode(newCard)) {
        throw StateError(
          'Visible $product fields differ: $oldCard vs $newCard',
        );
      }
      final oldObserved =
          output
              .where(
                (e) =>
                    selectedProduct(e) &&
                    !e.isCanceled &&
                    e.warnArea.isNotEmpty,
              )
              .map((e) => jsonEncode(shape(e)))
              .toList()
            ..sort();
      final rustObserved =
          (first['ordinaryObserved'] as List)
              .map(
                (row) => UnifiedQuakeData.fromMap(
                  Map<String, dynamic>.from(row as Map),
                ),
              )
              .map((e) => jsonEncode(shape(e)))
              .toList()
            ..sort();
      if (jsonEncode(oldObserved) != jsonEncode(rustObserved)) {
        final a = oldObserved
            .where((v) => !rustObserved.contains(v))
            .firstOrNull;
        final b = rustObserved
            .where((v) => !oldObserved.contains(v))
            .firstOrNull;
        throw StateError('Observed $product differs old=$a rust=$b');
      }
      final count = output.length;
      QuakeMessage? savedSelection;
      if (full) {
        final observed = output.singleWhere(
          (e) => e.eventId == '20261119022225' && selectedProduct(e),
        );
        QuakeMessage summary(String id) => QuakeMessage(
          source: QuakeSourceType.wolfx,
          eventId: id,
          location: observed.hypocenter,
          magnitude: observed.magnitude,
          depth: observed.depth,
          latitude: observed.lat!,
          longitude: observed.lng!,
          originTime: observed.originTime!,
          timeZone: 9,
        );
        savedSelection = summary(observed.eventId);
        final wrong = summary('20261119022226');
        final before = runtime.provider.unifiedEvents
            .map((e) => e.eventId)
            .toList();
        runtime.provider.selectHistoryMapProducts(savedSelection);
        runtime.provider.selectHistoryMapProducts(wrong);
        await Future<void>.delayed(const Duration(milliseconds: 180));
        if (runtime.provider.selectedInformationMapEvent?.eventId !=
                wrong.eventId ||
            runtime.provider.selectedInformationMapEvent?.warnArea != '') {
          throw StateError(
            'Queued older manual JMA selection overwrote a newer official ID',
          );
        }
        runtime.provider.selectHistoryMapProducts(savedSelection);
        final watch = Stopwatch()..start();
        while (runtime.provider.selectedInformationMapEvent?.warnArea !=
            observed.warnArea) {
          if (watch.elapsed > const Duration(seconds: 4)) {
            throw StateError(
              'Rust manual map did not bind the original observed areas',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        if (jsonEncode(
              runtime.provider.unifiedEvents.map((e) => e.eventId).toList(),
            ) !=
            jsonEncode(before)) {
          throw StateError('Reading observations changed live admissions');
        }
        runtime.provider.selectHistoryMapProducts(null);
      }
      if (lpgm) {
        final oldBulletin = visible(oldProvider)!.jmaLpgmBulletin!;
        final newBulletin =
            (card.currentWidget as UnifiedAlertCard).event.jmaLpgmBulletin!;
        final oldData = jsonEncode(ordered(oldBulletin.toMap()));
        final newData = jsonEncode(ordered(newBulletin.toMap()));
        if (oldData != newData ||
            oldBulletin.signature != newBulletin.signature ||
            newBulletin.stations.length != 5 ||
            newBulletin.regions.isEmpty) {
          throw StateError(
            'VXSE62 full observation body differs: $oldData vs $newData',
          );
        }
        await waitFor(2);
        await Future<void>.delayed(const Duration(milliseconds: 650));
        if (output.where((e) => e.isCanceled).length != 1 ||
            visible(oldProvider) != null ||
            visible(runtime.provider) != null ||
            card.currentWidget != null) {
          throw StateError(
            'Derived VXSE62 withdrawal did not clear both cards',
          );
        }
        final afterCancelCount = output.length;
        final afterCancelEffects = rustEffects.length;
        await waitFor(3);
        await Future<void>.delayed(const Duration(milliseconds: 650));
        if (output.length != afterCancelCount ||
            rustEffects.length != afterCancelEffects ||
            visible(oldProvider) != null ||
            visible(runtime.provider) != null) {
          throw StateError('Invalid max class 5 revived a withdrawn VXSE62');
        }
        result = {
          'ok': true,
          'wolfxHttpDetail': true,
          'oldEmits': count,
          'product': product,
          'ordinaryObserved': rustObserved.length,
          'activeCard': newCard,
          'selectedReports': ((first['body'] as Map)['reports'] as List).length,
          'regions': newBulletin.regions.length,
          'stations': newBulletin.stations.length,
          'withdrawCleared': true,
          'invalidClassIgnored': true,
        };
      } else {
        final effectCount = rustEffects.length;
        await waitFor(2);
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final second = await runtime.readWolfxDetailSelection();
        if (second['fresh'] != true ||
            jsonEncode(ordered(second['body'])) != firstBody ||
            output.length != count ||
            old.runningObservationSnapshot() == null) {
          throw StateError('304 did not keep the selected snapshot');
        }

        await waitFor(3);
        await Future<void>.delayed(const Duration(milliseconds: 350));
        final third = await runtime.readWolfxDetailSelection();
        if (third['fresh'] != false ||
            jsonEncode(ordered(third['body'])) != firstBody ||
            old.runningObservationSnapshot() != null) {
          throw StateError('HTTP 500 refreshed or discarded the old snapshot');
        }
        await waitFor(4);
        await Future<void>.delayed(const Duration(milliseconds: 350));
        final fourth = await runtime.readWolfxDetailSelection();
        if (fourth['fresh'] != true ||
            jsonEncode(ordered(fourth['body'])) != firstBody ||
            output.length != count) {
          throw StateError(
            'An unchanged MD5 replaced the selected report rows',
          );
        }
        await waitFor(5);
        old.stop();
        await runtime.stopWolfxDetail();
        old.start();
        await runtime.startWolfxDetailLoopback(uri);
        await Future<void>.delayed(const Duration(milliseconds: 1900));
        final afterRestart = await runtime.readWolfxDetailSelection();
        if (jsonEncode(ordered(afterRestart['body'])) != firstBody ||
            output.length != count ||
            rustEffects.length != effectCount ||
            runtime.provider.unifiedEvents.any((e) => !selectedProduct(e))) {
          throw StateError('Late HTTP response changed the stopped generation');
        }
        old.stop();
        await runtime.stopWolfxDetail();
        if (savedSelection != null) {
          final cold = WolfxJmaDetailFeed(client: client, now: now);
          try {
            final oldRows = await cold.observedReports();
            final expected = oldRows.singleWhere(
              (e) => e.eventId == savedSelection!.eventId,
            );
            final liveIds = runtime.provider.unifiedEvents
                .map((e) => e.eventId)
                .toList();
            final effects = rustEffects.length;
            runtime.provider.selectHistoryMapProducts(savedSelection);
            final deadline = Stopwatch()..start();
            while (runtime.provider.selectedInformationMapEvent?.warnArea !=
                expected.warnArea) {
              if (deadline.elapsed > const Duration(seconds: 4)) {
                throw StateError(
                  'Cold JMA manual lookup did not match old on-demand feed',
                );
              }
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
            runtime.provider.selectHistoryMapProducts(null);
            runtime.provider.selectHistoryMapProducts(savedSelection);
            await Future<void>.delayed(const Duration(milliseconds: 200));
            if (runtime.provider.selectedInformationMapEvent?.warnArea !=
                    expected.warnArea ||
                rustEffects.length != effects ||
                jsonEncode(
                      runtime.provider.unifiedEvents
                          .map((e) => e.eventId)
                          .toList(),
                    ) !=
                    jsonEncode(liveIds)) {
              throw StateError(
                'Cold lookup cache admitted or changed a live event',
              );
            }
          } finally {
            cold.dispose();
          }
        }
        result = {
          'ok': true,
          'wolfxHttpDetail': true,
          'oldEmits': count,
          'product': product,
          'ordinaryObserved': rustObserved.length,
          'activeCard': newCard,
          'selectedReports': ((first['body'] as Map)['reports'] as List).length,
          if (full) 'manualJmaObservedMap': true,
          if (full) 'manualJmaColdJoined': true,
        };
      }
    } catch (e, stack) {
      result = {'ok': false, 'error': '$e', 'stack': '$stack'};
    } finally {
      rendered?.remove();
      old.dispose();
      oldProvider.dispose();
      tts.enabled = oldTts;
      sound.enabled = oldSound;
      client.close();
      await alternate?.close();
    }
    await http.post(
      Uri.base.resolve('rq-lab-result'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode(result),
    );
  }

  Future<void> _verify() async {
    _change(() => _busy = true);
    Map<String, Object?> result;
    try {
      final fixture = await _fixture();
      await _open(fixture, manual: true);
      final owner = _owner!;
      final commands = (fixture['admit'] as Map);
      final identity = await owner.request({
        'kind': 'query',
        'command': {'op': 'key', 'event': commands['event']},
      });
      final eventId = (commands['event'] as Map)['eventId'];
      if (!(identity['result'] as String).contains(eventId as String)) {
        throw StateError('Rust event identity differs');
      }
      final baseline = (fixture['frames'] as List).cast<Map>();
      var count = 0;
      void near(num actual, Object? expected, double epsilon, String field) {
        if (!actual.isFinite || (actual - (expected as num)).abs() > epsilon) {
          throw StateError('Frame $count $field differs: $actual vs $expected');
        }
      }

      for (final row in baseline) {
        await owner.request({'kind': 'pulse', 'clockUs': row['clockUs']});
        final frame = _waves!.frames.single;
        if (frame.token != _tokens.single) {
          throw StateError('Wave view token differs');
        }
        final times = row['arrivals'] as List;
        final countdown = row['countdown'] as List;
        final progress = row['progress'] as List;
        near(frame.pRadiusKm, row['pKm'], 1e-10, 'P radius');
        near(frame.sRadiusKm, row['sKm'], 1e-10, 'S radius');
        near(frame.arrivalSeconds!.$1, times[0], 1e-10, 'P arrival');
        near(frame.arrivalSeconds!.$2, times[1], 1e-10, 'S arrival');
        near(frame.countdown.$1, countdown[0], 0, 'P countdown');
        near(frame.countdown.$2, countdown[1], 0, 'S countdown');
        near(frame.progress!.$1, progress[0], 1e-12, 'P progress');
        near(frame.progress!.$2, progress[1], 1e-12, 'S progress');
        count++;
      }
      if (count != 41) throw StateError('Expected 41 saved reference frames');
      await _requireSnapshotRenderer();
      final effects = _fakeEffects;
      final event = (commands['event'] as Map).cast<String, Object?>();
      final context = (commands['context'] as Map).cast<String, Object?>();
      final equal = await owner.compareEvents(event, event);
      if (!equal.sameBody ||
          owner.activeViews.length != 1 ||
          _boundUnifiedViews.length != 1 ||
          _boundUnifiedViews.single.eventId != event['eventId'] ||
          effects != 1) {
        throw StateError(
          'Wrong admitted view, comparison or fake effect count: ${owner.activeViews.length}, $effects',
        );
      }
      await owner.admitUnified(
        UnifiedQuakeData.fromMap(event),
        context,
        clockUs: (baseline.last['clockUs'] as num).toInt(),
      );
      if (_fakeEffects != effects) throw StateError('Duplicate effects');
      final saved = UnifiedQuakeData.fromMap(event);
      final firstArrival =
          saved.arrivedAt ?? DateTime.fromMicrosecondsSinceEpoch(0);
      final metadata = EewEventGroup(
        eventId: saved.eventId,
        reports: [saved],
        firstArrivedAt: firstArrival,
        captureEndedAt: firstArrival.add(const Duration(minutes: 1)),
      );
      final liveReport = saved.copyWith(reportNumText: '第999報');
      final oldHistory = metadata.addReport(liveReport);
      final restoredHistory = await owner.restoreStartupHistory(
        [metadata],
        [
          metadata.copyWith(reports: [liveReport]),
        ],
        {...context, 'historyLoaded': true, 'historyMaxPerSource': 10},
        clockUs: (baseline.last['clockUs'] as num).toInt(),
      );
      if (restoredHistory.length != 1 ||
          restoredHistory.single.reports.length != oldHistory.reports.length ||
          !identical(
            restoredHistory.single.reports.first,
            oldHistory.reports.first,
          ) ||
          !identical(
            restoredHistory.single.reports.last,
            oldHistory.reports.last,
          ) ||
          restoredHistory.single.captureEndedAt != metadata.captureEndedAt ||
          _fakeEffects != effects) {
        throw StateError(
          'Rust startup history lost stored metadata, order or effect parity',
        );
      }
      const prefKey = 'background_accepted_eew_report_nums';
      const storedRow = 'web-verify|4|1791858491000';
      await owner.importPreferenceRows({
        prefKey: [storedRow],
      }, clockUs: (baseline.last["clockUs"] as num).toInt());
      final exported = await owner.exportPreferenceRows();
      if (!exported.rows[prefKey]!.contains(storedRow)) {
        throw StateError('Missing fake preference row');
      }
      final superseded = owner
          .restoreStartupHistory(
            [metadata],
            [],
            {...context, 'historyLoaded': true},
            clockUs: (baseline.last['clockUs'] as num).toInt(),
          )
          .then(
            (_) => false,
            onError: (Object error) => error.toString().contains('superseded'),
          );
      await _stop();
      if (!await superseded)
        throw StateError('Late startup history survived stop');
      // The manual fixture owner is released before opening one automatic
      // session. This await observes Worker dispatch, not a UI/business tick.
      final automatic = Completer<void>();
      _automatic = automatic;
      await _open(fixture, manual: false, restoredRows: exported.rows);
      final restartedHistory = await _owner!.restoreStartupHistory(
        [metadata],
        [],
        {...context, 'historyLoaded': true, 'historyMaxPerSource': 10},
      );
      if (restartedHistory.length != 1 ||
          !identical(restartedHistory.single.reports.single, saved)) {
        throw StateError('Stopped history leaked into the next Worker');
      }
      final restored = await _owner!.exportPreferenceRows();
      if (!restored.rows[prefKey]!.contains(storedRow)) {
        throw StateError('Preference recovery failed');
      }
      await automatic.future.timeout(const Duration(seconds: 6));
      final automaticFrames = _frames;
      await _requireSnapshotRenderer();
      final productJson = await http.get(Uri.base.resolve('rq_lab_usgs.json'));
      if (productJson.statusCode != 200) {
        throw StateError('USGS fixture missing');
      }
      final raw = jsonDecode(productJson.body) as Map;
      final coord = (raw['geometry'] as Map)['coordinates'] as List;
      final props = raw['properties'] as Map;
      final product = UnifiedQuakeData.fromMap({
        'source': 'usgsShakeMap',
        'eventId': raw['id'],
        'titleText': props['title'],
        'magnitude': props['mag'],
        'lat': coord[1],
        'lng': coord[0],
        'depth': coord[2],
      });
      final item = QuakeMessage(
        source: QuakeSourceType.usgs,
        eventId: raw['id'] as String,
        latitude: (coord[1] as num).toDouble(),
        longitude: (coord[0] as num).toDouble(),
        depth: (coord[2] as num).toDouble(),
        magnitude: (props['mag'] as num).toDouble(),
        originTime: DateTime.fromMillisecondsSinceEpoch(
          props['time'] as int,
          isUtc: true,
        ),
        location: props['place'] as String,
      );
      final inserted = await _owner!.upsertBucketAsync(
        'usgsEqlist',
        [],
        item,
        false,
      );
      final duplicate = await _owner!.upsertBucketAsync(
        'usgsEqlist',
        inserted.rows,
        item,
        true,
      );
      final old = await _owner!.request({
        'kind': 'query',
        'command': {
          'op': 'bucketUpsert',
          'bucket': 'usgsEqlist',
          'rows': [encodeCatalogEvent(item, 1)],
          'incoming': encodeCatalogEvent(item, 1),
          'replayOnly': true,
        },
      });
      if (inserted.rows.length != 1 ||
          duplicate.rows.length != 1 ||
          !identical(inserted.rows.single, item) ||
          !identical(duplicate.rows.single, item) ||
          duplicate.notifications != (old['result'] as Map)['notifications']) {
        throw StateError(
          'Typed saved USGS catalog differs from the old Rust query: ${inserted.rows.length}/${duplicate.rows.length}/${duplicate.notifications} vs ${old['result']}',
        );
      }
      Future<List<QuakeMessage>> projection(double mag) =>
          _owner!.projectCatalog(
            {'usgsEqlist': inserted.rows},
            sourceFilter: {'usgsEqlist'},
            magnitudeFilter: mag,
            bucketFilters: {},
          );
      final projected = await projection(0);
      final unchanged = await projection(0);
      final filtered = await projection(item.magnitude + 1);
      if (!identical(projected.single, item) ||
          !identical(unchanged.single, item) ||
          filtered.isNotEmpty) {
        throw StateError(
          'Rust catalog projection failed identity, no-op or filter',
        );
      }
      final afterAdmitEffects = _fakeEffects;
      final published = await _owner!.submitProductSlot(
        'usgsShakeMap',
        product,
      );
      if (!published.active.any(
            (view) =>
                view.eventId == product.eventId &&
                view.source == 'usgsShakeMap',
          ) ||
          _boundUnifiedViews.any((view) => view.source == 'usgsShakeMap')) {
        throw StateError(
          'Typed USGS product must reach exactly one snapshot sink',
        );
      }
      final removed = await _owner!.submitProductSlot('usgsShakeMap', null);
      if (removed.revision != published.revision + 1 ||
          _fakeEffects != afterAdmitEffects ||
          removed.active.any((view) => view.source == 'usgsShakeMap')) {
        throw StateError(
          'USGS replacement emitted an extra effect or failed removal',
        );
      }
      await _stop();
      final waveLegacyLeases = EventAnimationClock.instance.activeLeaseCount;
      final waveLegacyTableLoaded = TravelTimeService().isLoaded;
      await _verifyRealBrowserBootstrap(saved, context);
      await _verifyProductionProviderBinding(saved, context);
      await _verifyActivationBoundary(saved, context);
      await _checkProviderAdmission(saved, context);
      await _verifyWolfxRawProvider();
      await _verifyPhysicalWolfx();
      await _verifyPhysicalMixedWolfx();
      await _verifyPhysicalMixedWolfx(cenc: true);
      await _verifyLpgmIngress();
      await _verifyRecorder(saved);
      await _verifyStationArchive(saved, context);
      _change(() => _status = '已验证 41 帧波圈，离线样本已停止');
      result = {
        'ok': true,
        'frames': count,
        'automaticFrames': automaticFrames,
        'productionRenderer': true,
        'dartSessionContract': true,
        'typedProductSlot': true,
        'typedCatalogUpsert': true,
        'typedCatalogProjection': true,
        'typedStartupHistory': true,
        'providerAdmissionAndEffects': true,
        'providerHistoryCheckpoint': true,
        'providerObsLifecycle': true,
        'providerLpgmIngress': true,
        'providerRecorderLifecycle': true,
        'providerStationArchive': true,
        'realBrowserBootstrap': true,
        'productionProviderBinding': true,
        'wolfxRawProvider': true,
        'wolfxPhysicalLifecycle': true,
        'wolfxPhysicalMixedCwaJma': true,
        'wolfxPhysicalMixedCwaCenc': true,
        'fakeEffects': effects,
        'legacyWaveClockLeases': waveLegacyLeases,
        'legacyTravelTableLoaded': waveLegacyTableLoaded,
      };
    } catch (error, stack) {
      result = {
        'ok': false,
        'error': error.toString(),
        'stack': stack.toString(),
      };
      _change(() => _status = error.toString());
    } finally {
      _automatic = null;
      _owner?.dispose();
      _owner = null;
      _change(() => _busy = false);
    }
    // Present only in the explicit verification run, same-origin and loopback
    // in the supplied harness. No telemetry in the interactive lab.
    await http.post(
      Uri.base.resolve('rq-lab-result'),
      body: jsonEncode(result),
    );
  }

  @override
  void dispose() {
    _owner?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final frame = _waves?.frames.firstOrNull;
    return Scaffold(
      appBar: AppBar(title: const Text('RhythmQuake · Rust Web 离线工作台')),
      body: Center(
        child: SizedBox(
          width: 660,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(_status, semanticsLabel: _status),
              const SizedBox(height: 12),
              Text('活动事件 ${_tokens.length} · Rust 已绘帧 $_frames'),
              SizedBox(
                height: 260,
                width: 500,
                child: FlutterMap(
                  options: MapOptions(
                    initialCenter: LatLng(
                      _marker?.latitude ?? 32.4,
                      _marker?.longitude ?? 130.4,
                    ),
                    initialZoom: 7,
                    interactionOptions: const InteractionOptions(
                      flags: InteractiveFlag.none,
                    ),
                  ),
                  children: [
                    const ColoredBox(color: Color(0xFF25364A)),
                    if (_marker case final event? when _tokens.length == 1)
                      WebRustWaveLayer(
                        key: _waveMapKey,
                        event: event,
                        activeViewToken: _tokens.single,
                        snapshot: _waves,
                        userPosition: _receiver,
                      ),
                  ],
                ),
              ),
              if (frame != null)
                Text(
                  'P ${frame.pRadiusKm.toStringAsFixed(3)} km    S ${frame.sRadiusKm.toStringAsFixed(3)} km',
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                children: [
                  FilledButton(
                    onPressed: _busy ? null : _start,
                    child: const Text('回放熊本样本'),
                  ),
                  OutlinedButton(
                    onPressed: _owner == null || _busy
                        ? null
                        : () async {
                            _change(() => _busy = true);
                            try {
                              await _stop();
                            } catch (error) {
                              _change(() => _status = error.toString());
                            } finally {
                              _change(() => _busy = false);
                            }
                          },
                    child: const Text('停止'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
