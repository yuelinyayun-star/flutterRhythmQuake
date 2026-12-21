import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/system_voice_availability.dart';
import 'native_windows_tts.dart';
import 'native_eew_voice_reports.dart';

class TtsVoiceOption {
  final String id;
  final String label;
  final String name;
  final String? locale;

  const TtsVoiceOption({
    required this.id,
    required this.label,
    required this.name,
    this.locale,
  });

  static const systemDefault = TtsVoiceOption(
    id: '',
    label: '\u7cfb\u7edf\u9ed8\u8ba4',
    name: '',
  );
}

enum EewSpeechKind { first, update, caution, warn, finalReport, cancel }

class _TtsJob {
  String text;
  final Duration delay;
  final bool interrupt;
  final String? eewEventKey;
  final String? eventKey;
  final bool Function()? isCurrent;
  final EewSpeechKind? eewKind;
  final DateTime? expiresAt;
  bool obsolete = false;
  bool playbackStarted = false;
  Completer<void>? playbackCanceled;

  void cancel() {
    obsolete = true;
    if (playbackCanceled?.isCompleted == false) playbackCanceled!.complete();
  }

  _TtsJob({
    required this.text,
    this.delay = Duration.zero,
    this.interrupt = false,
    this.eewEventKey,
    this.eventKey,
    this.isCurrent,
    this.eewKind,
    this.expiresAt,
  });

  bool get isCriticalEew => eewKind != null && eewKind != EewSpeechKind.update;

  int get priority => switch (eewKind) {
    EewSpeechKind.cancel => 0,
    EewSpeechKind.warn => 1,
    EewSpeechKind.first ||
    EewSpeechKind.caution ||
    EewSpeechKind.finalReport => 2,
    EewSpeechKind.update => 3,
    null => 4,
  };
}

class TtsService {
  static final TtsService _instance = TtsService._internal();
  factory TtsService() => _instance;
  TtsService._internal({
    bool? rustQueueRequired,
    NativeSpeechQueue? Function()? openRustQueue,
  }) : _rustQueueRequiredOverride = rustQueueRequired,
       _openRustQueue = openRustQueue ?? NativeSpeechQueue.open;

  // Production always uses the singleton. An isolated host can compare the
  // old queue and simulate a missing DLL without changing the App's gate.
  @visibleForTesting
  factory TtsService.forTesting({
    bool? rustQueueRequired,
    NativeSpeechQueue? Function()? openRustQueue,
  }) => TtsService._internal(
    rustQueueRequired: rustQueueRequired,
    openRustQueue: openRustQueue,
  );

  final bool? _rustQueueRequiredOverride;
  final NativeSpeechQueue? Function() _openRustQueue;

  static const enabledKey = 'tts_enabled';
  static const eventEnabledKey = 'tts_event_enabled';
  static const countdownEnabledKey = 'tts_countdown_enabled';
  static const updateEnabledKey = 'tts_update_enabled';
  static const voiceIdKey = 'tts_voice_id';
  static const speechRateKey = 'tts_speech_rate';
  static const pitchKey = 'tts_pitch';
  static const volumeKey = 'tts_volume';
  static const gptSovitsEnabledKey = 'tts_gpt_sovits_enabled';
  static const gptSovitsUrlKey = 'tts_gpt_sovits_url';
  static const gptSovitsRefAudioKey = 'tts_gpt_sovits_ref_audio';
  static const gptSovitsPromptTextKey = 'tts_gpt_sovits_prompt_text';
  static const _dedupeEntryTtl = Duration(hours: 1);
  static const _dedupeEntryLimit = 256;

  final FlutterTts _flutterTts = FlutterTts();
  final Queue<_TtsJob> _queue = Queue<_TtsJob>();
  final Map<String, ({DateTime at, String? text})> _lastSpokenAt = {};

  bool _initialized = false;
  bool _engineReady = false;
  bool _processing = false;

  /// Playback state only; display timing policies live in the native engine.
  final ValueNotifier<bool> speakingNotifier = ValueNotifier(false);
  int _generation = 0;
  int _gptSovitsGeneration = 0;
  int _windowsGeneration = 0;
  _TtsJob? _activeJob;
  Completer<void>? _activeDelayCanceled;
  Completer<void>? _gptSovitsPlaybackCanceled;
  Completer<void>? _windowsPlaybackCanceled;
  Future<void>? _playbackStopFuture;
  AudioPlayer? _gptSovitsPlayer;
  AudioPlayer? _windowsTtsPlayer;
  @visibleForTesting
  Future<void> Function(String text)? windowsSpeechOverrideForTest;
  @visibleForTesting
  Future<void> Function()? stopPlaybackOverrideForTest;
  @visibleForTesting
  int Function()? rustQueueMonotonicOverrideForTest;
  @visibleForTesting
  Map<String, dynamic> Function(String operation, Map<String, dynamic> inputs)?
  rustStepOverrideForTest;

  // Test seam: lets a Windows host exercise the Android foreground route
  // without changing the production platform gate.
  @visibleForTesting
  bool? debugAndroidOverride;

  bool get _isAndroid =>
      !kIsWeb && (debugAndroidOverride ?? Platform.isAndroid);
  bool get _isWindows => !kIsWeb && !_isAndroid && Platform.isWindows;

  // Fixed when the singleton first uses playback: the two arbiters never run
  // together, including for ordinary alerts and settings previews.
  bool get _requiresRustQueue =>
      _rustQueueRequiredOverride ?? (_isAndroid || _isWindows);

  String get _platformLabel => _isAndroid
      ? 'Android'
      : (_isWindows ? 'Windows' : Platform.operatingSystem);

  // Android and Windows builds cannot opt out of the native queue or
  // silently use the compatibility queue; the old opt-in remains elsewhere.
  late final NativeSpeechQueue? _rustQueue = _initializeRustQueue();

  Object? _rustSpeechQueueError;
  Object? get rustSpeechQueueError {
    if (_requiresRustQueue && _rustQueue == null) return _rustSpeechQueueError;
    return null;
  }

  NativeSpeechQueue? _initializeRustQueue() {
    if (!_requiresRustQueue &&
        !(_rustQueueRequiredOverride == null &&
            const bool.fromEnvironment('RQ_TTS_RUST_SHARED_QUEUE'))) {
      return null;
    }
    try {
      final queue = _openRustQueue();
      if (queue != null || !_requiresRustQueue) return queue;
      throw StateError('$_platformLabel Rust speech queue ABI unavailable');
    } catch (error) {
      if (!_requiresRustQueue) rethrow;
      _rustSpeechQueueError = error;
      debugPrint(
        '$_platformLabel speech queue unavailable; queue playback disabled: '
        '$error',
      );
      return null;
    }
  }

  late final _speechClock = clock.stopwatch()..start();
  final Map<int, bool Function()> _rustCurrentChecks = {};
  @visibleForTesting
  bool get usesRustSpeechQueue => _rustQueue != null;

  int _rustNextRef = 0;
  int _rustDedupeCount = 0;
  Timer? _rustTimer;
  ({int ticket, _TtsJob job})? _rustPlayback;
  Future<void>? _rustStopAwait;

  int get _rustNow =>
      rustQueueMonotonicOverrideForTest?.call() ??
      _speechClock.elapsedMilliseconds;
  List<TtsVoiceOption> _voices = const [TtsVoiceOption.systemDefault];

  bool enabled = false;
  bool eventEnabled = false;
  bool countdownEnabled = false;
  bool updateEnabled = false;
  String voiceId = '';
  double speechRate = 0.58;
  double pitch = 1.0;
  double volume = 1.0;
  bool gptSovitsEnabled = false;
  String gptSovitsUrl = 'http://localhost:9880';
  String gptSovitsRefAudioPath = '';
  String gptSovitsPromptText = '';
  String _lastGptSovitsEndpoint = 'tts';

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    final prefs = await SharedPreferences.getInstance();
    enabled = prefs.getBool(enabledKey) ?? false;
    eventEnabled = prefs.getBool(eventEnabledKey) ?? false;
    countdownEnabled = prefs.getBool(countdownEnabledKey) ?? false;
    updateEnabled = prefs.getBool(updateEnabledKey) ?? false;
    voiceId = prefs.getString(voiceIdKey) ?? '';
    speechRate = prefs.getDouble(speechRateKey) ?? 0.58;
    pitch = prefs.getDouble(pitchKey) ?? 1.0;
    volume = prefs.getDouble(volumeKey) ?? 1.0;
    gptSovitsEnabled = prefs.getBool(gptSovitsEnabledKey) ?? false;
    gptSovitsUrl = prefs.getString(gptSovitsUrlKey) ?? 'http://localhost:9880';
    gptSovitsRefAudioPath = prefs.getString(gptSovitsRefAudioKey) ?? '';
    gptSovitsPromptText = prefs.getString(gptSovitsPromptTextKey) ?? '';
  }

  Future<List<TtsVoiceOption>> loadVoices() async {
    await _ensureInitialized();
    if (_isWindows) {
      return _loadWindowsVoices();
    }
    try {
      await _ensureEngineReady();
      if (!_engineReady) return _voices;
      final raw = await _flutterTts.getVoices.timeout(
        const Duration(seconds: 5),
      );
      final parsed = <TtsVoiceOption>[TtsVoiceOption.systemDefault];
      if (raw is List) {
        for (final item in raw) {
          if (item is! Map) continue;
          final name = item['name']?.toString() ?? '';
          final locale =
              item['locale']?.toString() ?? item['language']?.toString();
          if (name.isEmpty) continue;
          final id = _voiceId(name, locale);
          final label = locale == null || locale.isEmpty
              ? name
              : '$name ($locale)';
          if (parsed.every((voice) => voice.id != id)) {
            parsed.add(
              TtsVoiceOption(id: id, label: label, name: name, locale: locale),
            );
          }
        }
      }
      parsed.sort(_sortVoice);
      _voices = parsed;
    } catch (e) {
      debugPrint('[TTS] load voices error: $e');
      _voices = const [TtsVoiceOption.systemDefault];
    }
    return _voices;
  }

  List<TtsVoiceOption> get voices => List.unmodifiable(_voices);

  Future<void> configure({
    bool? enabled,
    bool? eventEnabled,
    bool? countdownEnabled,
    bool? updateEnabled,
    String? voiceId,
    double? speechRate,
    double? pitch,
    double? volume,
    bool? gptSovitsEnabled,
    String? gptSovitsUrl,
    String? gptSovitsRefAudioPath,
    String? gptSovitsPromptText,
    bool persist = true,
  }) async {
    await _ensureInitialized();
    if (enabled != null) this.enabled = enabled;
    if (eventEnabled != null) this.eventEnabled = eventEnabled;
    if (countdownEnabled != null) this.countdownEnabled = countdownEnabled;
    if (updateEnabled != null) this.updateEnabled = updateEnabled;
    if (voiceId != null) this.voiceId = voiceId;
    if (speechRate != null) this.speechRate = speechRate;
    if (pitch != null) this.pitch = pitch;
    if (volume != null) this.volume = volume;
    if (gptSovitsEnabled != null) this.gptSovitsEnabled = gptSovitsEnabled;
    if (gptSovitsUrl != null) this.gptSovitsUrl = gptSovitsUrl;
    if (gptSovitsRefAudioPath != null) {
      this.gptSovitsRefAudioPath = gptSovitsRefAudioPath;
    }
    if (gptSovitsPromptText != null) {
      this.gptSovitsPromptText = gptSovitsPromptText;
    }

    if (!this.gptSovitsEnabled && _engineReady && (kIsWeb || !_isWindows)) {
      await _applyEngineConfig();
    }

    if (!persist) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(enabledKey, this.enabled);
    await prefs.setBool(eventEnabledKey, this.eventEnabled);
    await prefs.setBool(countdownEnabledKey, this.countdownEnabled);
    await prefs.setBool(updateEnabledKey, this.updateEnabled);
    await prefs.setString(voiceIdKey, this.voiceId);
    await prefs.setDouble(speechRateKey, this.speechRate);
    await prefs.setDouble(pitchKey, this.pitch);
    await prefs.setDouble(volumeKey, this.volume);
    await prefs.setBool(gptSovitsEnabledKey, this.gptSovitsEnabled);
    await prefs.setString(gptSovitsUrlKey, this.gptSovitsUrl);
    await prefs.setString(gptSovitsRefAudioKey, this.gptSovitsRefAudioPath);
    await prefs.setString(gptSovitsPromptTextKey, this.gptSovitsPromptText);
  }

  Future<bool> testGptSovitsConnection({
    String? url,
    String? refAudioPath,
    String? promptText,
  }) async {
    await _ensureInitialized();
    final targetUrl = (url ?? gptSovitsUrl).trim();
    final targetRefAudio = (refAudioPath ?? gptSovitsRefAudioPath).trim();
    final targetPromptText = (promptText ?? gptSovitsPromptText).trim();
    if (targetRefAudio.isEmpty || targetPromptText.isEmpty) return false;

    try {
      final resp = await _requestGptSovitsAudio(
        url: targetUrl,
        text: 'test',
        refAudioPath: targetRefAudio,
        promptText: targetPromptText,
        timeout: const Duration(seconds: 8),
      );
      if (resp == null) {
        return false;
      }
      return resp.bodyBytes.isNotEmpty && _looksLikeAudio(resp);
    } catch (e) {
      debugPrint('[GPT-SoVITS] test error: $e');
      return false;
    }
  }

  Future<void> speakEvent(
    String text, {
    required String dedupeKey,
    String? eventKey,
    bool Function()? isCurrent,
    bool isUpdate = false,
    Duration delay = const Duration(milliseconds: 1150),
  }) async {
    if (_rustQueue != null) {
      await _ensureInitialized();
      int? ref;
      if (isCurrent != null) {
        // Rust decides event/update/master gates and empty cleaned text
        // before the host validity callback is read, matching legacy
        // speakEvent. A closed gate never calls isCurrent or writes dedupe.
        final gate = _rustStep('event-gate', {
          'body': text,
          'isUpdate': isUpdate,
        });
        if (gate['open'] != true || !isCurrent()) {
          await _rustStopAwait;
          return;
        }
        ref = ++_rustNextRef;
        _rustCurrentChecks[ref] = isCurrent;
      }
      // Rust owns eventEnabled/updateEnabled, text cleaning, the event:
      // dedupe key/window, delay and FIFO enqueue. Flutter only supplies the
      // host validity result/callback and the shared plugin bridge.
      _applyRustSpeech('event', {
        'key': eventKey,
        'dedupe': dedupeKey,
        'body': text,
        'isUpdate': isUpdate,
        'current': true,
        'opaque': ref,
        'delayMs': delay.inMilliseconds,
      });
      await _rustStopAwait;
      return;
    }
    if (_requiresRustQueue) return;
    if (!eventEnabled) return Future.value();
    if (isUpdate && !updateEnabled) return Future.value();
    return speak(
      text,
      dedupeKey: 'event:$dedupeKey',
      eventKey: eventKey,
      isCurrent: isCurrent,
      dedupeWindow: const Duration(seconds: 4),
      delay: delay,
      interrupt: false,
    );
  }

  // This formal Windows information contract accepts both legacy templates.
  // Rust owns gate, phase, dedupe and delay, then uses the same speech queue.
  Object? _rustJmaInformationError;
  Object? get rustJmaInformationError => _rustJmaInformationError;
  void queueWindowsJmaInformation({
    required String key,
    required String source,
    required String title,
    required String report,
    required bool useShindo,
    required bool isLpgm,
    required bool isVolcano,
    required bool isFirst,
    required String firstBody,
    required String updateBody,
  }) {
    if (_rustJmaInformationError != null) return;
    if (_rustQueue == null) {
      _rustJmaInformationError =
          rustSpeechQueueError ??
          StateError('Windows Rust JMA information queue unavailable');
      return;
    }
    try {
      _applyRustSpeech('jma-information', {
        'key': key,
        'source': source,
        'title': title,
        'report': report,
        'useShindo': useShindo,
        'isLpgm': isLpgm,
        'isVolcano': isVolcano,
        'first': isFirst,
        'firstBody': _cleanText(firstBody),
        'updateBody': _cleanText(updateBody),
      });
    } catch (error) {
      _rustJmaInformationError = error;
      debugPrint(
        'Windows Rust JMA information selection unavailable; JMA information voice disabled: $error',
      );
    }
  }

  // Android ordinary JMA information: Rust owns wording, report status, the
  // event/update switches, the event: dedupe key/window, 1250 ms delay and
  // FIFO enqueue. The Android formal route only sends ordinary jmaEqlist
  // events (useShindo, not LPGM, no volcano, not 遠地噴火); other classes keep
  // their existing Android routes.
  Object? _rustAndroidJmaInformationError;
  Object? get rustAndroidJmaInformationError => _rustAndroidJmaInformationError;
  void queueAndroidJmaInformation({
    required String key,
    required String source,
    required String title,
    required String report,
    required String hypocenter,
    required double magnitude,
    required double depth,
    required String maxIntensity,
    required bool useShindo,
    required bool isJmaLpgm,
    required bool isCanceled,
    required String warnArea,
    required String? volcanoDisplayLocation,
    required bool isFirst,
  }) {
    if (_rustAndroidJmaInformationError != null) return;
    if (_rustQueue == null) {
      _rustAndroidJmaInformationError =
          rustSpeechQueueError ??
          StateError('Android Rust JMA information queue unavailable');
      debugPrint(
        'Android Rust JMA information selection unavailable; JMA information voice disabled: '
        '$_rustAndroidJmaInformationError',
      );
      return;
    }
    try {
      _applyRustSpeech('jma-ordinary-information', {
        'key': key,
        'source': source,
        'title': title,
        'report': report,
        'hypocenter': hypocenter,
        'magnitude': magnitude.isFinite ? magnitude : magnitude.toString(),
        'depth': depth.isFinite ? depth : depth.toString(),
        'maxIntensity': maxIntensity,
        'useShindo': useShindo,
        'isJmaLpgm': isJmaLpgm,
        'isCanceled': isCanceled,
        'warnArea': warnArea,
        'volcano': volcanoDisplayLocation == null
            ? null
            : {'displayLocation': volcanoDisplayLocation},
        'first': isFirst,
      });
    } catch (error) {
      _rustAndroidJmaInformationError = error;
      debugPrint(
        'Android Rust JMA information selection unavailable; JMA information voice disabled: '
        '$error',
      );
    }
  }

  // Android LPGM information: only the two supported Android entries
  // (`jmaLpgm` source and `jmaEqlist` with `isJmaLpgm`) use this op. Rust
  // owns wording, report status, the event/update switches, the event:
  // dedupe key/window, 1250 ms delay and FIFO enqueue. Its error latch is
  // independent from ordinary JMA information, so either capability can be
  // unavailable without affecting the other or legacy event speech.
  Object? _rustAndroidJmaLpgmInformationError;
  Object? get rustAndroidJmaLpgmInformationError =>
      _rustAndroidJmaLpgmInformationError;
  void queueAndroidJmaLpgmInformation({
    required String key,
    required String source,
    required String title,
    required String report,
    required String hypocenter,
    required double magnitude,
    required double depth,
    required String maxIntensity,
    required bool useShindo,
    required bool isJmaLpgm,
    required bool isCanceled,
    required String warnArea,
    required bool isFirst,
  }) {
    if (_rustAndroidJmaLpgmInformationError != null) return;
    if (_rustQueue == null) {
      _rustAndroidJmaLpgmInformationError =
          rustSpeechQueueError ??
          StateError('Android Rust LPGM information queue unavailable');
      debugPrint(
        'Android Rust LPGM information selection unavailable; LPGM voice disabled: '
        '$_rustAndroidJmaLpgmInformationError',
      );
      return;
    }
    try {
      _applyRustSpeech('jma-lpgm-information', {
        'key': key,
        'source': source,
        'title': title,
        'report': report,
        'hypocenter': hypocenter,
        'magnitude': magnitude.isFinite ? magnitude : magnitude.toString(),
        'depth': depth.isFinite ? depth : depth.toString(),
        'maxIntensity': maxIntensity,
        'useShindo': useShindo,
        'isJmaLpgm': isJmaLpgm,
        'isCanceled': isCanceled,
        'warnArea': warnArea,
        'first': isFirst,
      });
    } catch (error) {
      _rustAndroidJmaLpgmInformationError = error;
      debugPrint(
        'Android Rust LPGM information selection unavailable; LPGM voice disabled: '
        '$error',
      );
    }
  }

  // Android JMA distant-eruption information (`遠地噴火`): only the
  // `jmaEqlist` entry with a `遠地噴火` title, not LPGM and no local-volcano
  // payload, uses this op. Rust owns wording, report status, gates, dedupe,
  // 1250 ms delay and FIFO enqueue through the shared event_speech queue. Its
  // error latch is independent, so a missing capability disables only this
  // class without Dart fallback or affecting other speech.
  Object? _rustAndroidJmaFarEruptionInformationError;
  Object? get rustAndroidJmaFarEruptionInformationError =>
      _rustAndroidJmaFarEruptionInformationError;
  void queueAndroidJmaFarEruptionInformation({
    required String key,
    required String source,
    required String title,
    required String report,
    required String hypocenter,
    required double magnitude,
    required double depth,
    required String maxIntensity,
    required bool useShindo,
    required bool isJmaLpgm,
    required bool isCanceled,
    required String warnArea,
    required bool isFirst,
  }) {
    if (_rustAndroidJmaFarEruptionInformationError != null) return;
    if (_rustQueue == null) {
      _rustAndroidJmaFarEruptionInformationError =
          rustSpeechQueueError ??
          StateError(
            'Android Rust JMA far eruption information queue unavailable',
          );
      debugPrint(
        'Android Rust JMA far eruption information selection unavailable; far eruption voice disabled: '
        '$_rustAndroidJmaFarEruptionInformationError',
      );
      return;
    }
    try {
      _applyRustSpeech('jma-far-eruption-information', {
        'key': key,
        'source': source,
        'title': title,
        'report': report,
        'hypocenter': hypocenter,
        'magnitude': magnitude.isFinite ? magnitude : magnitude.toString(),
        'depth': depth.isFinite ? depth : depth.toString(),
        'maxIntensity': maxIntensity,
        'useShindo': useShindo,
        'isJmaLpgm': isJmaLpgm,
        'isCanceled': isCanceled,
        'warnArea': warnArea,
        'first': isFirst,
      });
    } catch (error) {
      _rustAndroidJmaFarEruptionInformationError = error;
      debugPrint(
        'Android Rust JMA far eruption information selection unavailable; far eruption voice disabled: '
        '$error',
      );
    }
  }

  // Android foreground information outside the dedicated JMA ordinary/LPGM/
  // far-eruption contracts. Rust owns wording, report status, event/update
  // gates, the event: dedupe key/window, 1250 ms delay, FIFO enqueue and the
  // EMSC host-key/opaque callback wiring. Its error latch is independent, so a
  // missing capability disables only this class without Dart fallback.
  Object? _rustAndroidInformationError;
  Object? get rustAndroidInformationError => _rustAndroidInformationError;
  void queueAndroidInformation({
    required String key,
    required String source,
    required String title,
    required String report,
    required String hypocenter,
    required double magnitude,
    required double depth,
    required String maxIntensity,
    required bool useShindo,
    required bool isJmaLpgm,
    required bool isCanceled,
    required String warnArea,
    required String? volcanoDisplayLocation,
    required bool isFirst,
    String? eventKey,
    bool Function()? isCurrent,
  }) {
    if (_rustAndroidInformationError != null) return;
    if (_rustQueue == null) {
      _rustAndroidInformationError =
          rustSpeechQueueError ??
          StateError('Android Rust information queue unavailable');
      debugPrint(
        'Android Rust information selection unavailable; information voice disabled: '
        '$_rustAndroidInformationError',
      );
      return;
    }
    try {
      final fields = <String, dynamic>{
        'key': key,
        'source': source,
        'title': title,
        'report': report,
        'hypocenter': hypocenter,
        'magnitude': magnitude.isFinite ? magnitude : magnitude.toString(),
        'depth': depth.isFinite ? depth : depth.toString(),
        'maxIntensity': maxIntensity,
        'useShindo': useShindo,
        'isJmaLpgm': isJmaLpgm,
        'isCanceled': isCanceled,
        'warnArea': warnArea,
        'volcano': volcanoDisplayLocation == null
            ? null
            : {'displayLocation': volcanoDisplayLocation},
        'first': isFirst,
      };
      int? ref;
      if (eventKey != null && isCurrent != null) {
        // EMSC keeps the legacy speakEvent order: Rust answers the closed
        // gate before the host callback is read; the callback is then bound to
        // the queued job by opaque reference.
        final gate = _rustStep('android-information-gate', fields);
        if (gate['open'] != true || !isCurrent()) return;
        ref = ++_rustNextRef;
        _rustCurrentChecks[ref] = isCurrent;
      }
      _applyRustSpeech('android-information', {
        ...fields,
        'eventKey': eventKey,
        'current': true,
        'opaque': ref,
      });
    } catch (error) {
      _rustAndroidInformationError = error;
      debugPrint(
        'Android Rust information selection unavailable; information voice disabled: '
        '$error',
      );
    }
  }

  // Android EEW reports resolved by the shared Rust owner. The owner already
  // produced the kind/dedupe/body; this submits the shared queue `report` op
  // directly so Rust owns the event/update gates, dedupe window and expiry.
  Object? _rustAndroidEewReportError;
  Object? get rustAndroidEewReportError => _rustAndroidEewReportError;
  void queueAndroidEewReport({
    required String key,
    required EewSpeechKind kind,
    required String dedupeKey,
    required String body,
  }) {
    if (_rustAndroidEewReportError != null) return;
    if (_rustQueue == null) {
      _rustAndroidEewReportError =
          rustSpeechQueueError ??
          StateError('Android Rust EEW report queue unavailable');
      debugPrint(
        'Android Rust EEW report speech unavailable; EEW voice disabled: '
        '$_rustAndroidEewReportError',
      );
      return;
    }
    try {
      _applyRustSpeech('report', {
        'key': key,
        'kind': kind.name,
        'body': body,
        'dedupe': dedupeKey.startsWith('event:')
            ? dedupeKey.substring('event:'.length)
            : dedupeKey,
        'delayMs': 1250,
      });
    } catch (error) {
      _rustAndroidEewReportError = error;
      debugPrint(
        'Android Rust EEW report speech unavailable; EEW voice disabled: $error',
      );
    }
  }

  Future<void> speakEew(
    String text, {
    required String eventKey,
    required String dedupeKey,
    required EewSpeechKind kind,
    Duration delay = const Duration(milliseconds: 1250),
  }) {
    if (!eventEnabled) return Future.value();
    if (!_requiresRustQueue &&
        _rustQueue == null &&
        kind == EewSpeechKind.update &&
        !updateEnabled &&
        !_queue.any(
          (job) => job.eewEventKey == eventKey && job.isCriticalEew,
        ) &&
        !(_activeJob?.eewEventKey == eventKey &&
            _activeJob?.isCriticalEew == true &&
            _activeJob?.playbackStarted == false)) {
      return Future.value();
    }
    return speak(
      text,
      dedupeKey: 'event:$dedupeKey',
      dedupeWindow: const Duration(seconds: 4),
      delay: delay,
      eewEventKey: eventKey,
      eewKind: kind,
    );
  }

  Future<void> speakCountdown(String eventId, int seconds) {
    if (_rustQueue != null) {
      return _rustCountdown(eventId, seconds);
    }
    if (_requiresRustQueue || !countdownEnabled) return Future.value();
    if (_hasCriticalEewSpeech) return Future.value();
    return speak(
      '$seconds',
      dedupeKey: 'countdown:$eventId:$seconds',
      dedupeWindow: const Duration(seconds: 30),
      interrupt: true,
      preserveCriticalEew: true,
    );
  }

  Future<void> speakArrival(String eventId) {
    if (_rustQueue != null) {
      return _rustCountdown(eventId, null);
    }
    if (_requiresRustQueue || !countdownEnabled) return Future.value();
    if (_hasCriticalEewSpeech) return Future.value();
    return speak(
      '\u5730\u9707\u6ce2\u5230\u8fbe\u3002',
      dedupeKey: 'arrival:$eventId',
      dedupeWindow: const Duration(minutes: 3),
      interrupt: true,
      preserveCriticalEew: true,
    );
  }

  Future<void> speak(
    String text, {
    String? dedupeKey,
    Duration dedupeWindow = Duration.zero,
    Duration delay = Duration.zero,
    bool interrupt = false,
    String? eewEventKey,
    String? eventKey,
    bool Function()? isCurrent,
    EewSpeechKind? eewKind,
    bool preserveCriticalEew = false,
  }) async {
    await _ensureInitialized();
    final cleaned = _cleanText(text);
    if (!enabled || cleaned.isEmpty || isCurrent?.call() == false) return;

    if (_rustQueue != null) {
      if (eewEventKey != null && eewKind != null) {
        final key = dedupeKey!;
        _applyRustSpeech('report', {
          'key': eewEventKey,
          'kind': eewKind.name,
          'body': cleaned,
          'dedupe': key.startsWith('event:') ? key.substring(6) : key,
          'delayMs': delay.inMilliseconds,
        });
      } else {
        int? ref;
        if (isCurrent != null) {
          ref = ++_rustNextRef;
          _rustCurrentChecks[ref] = isCurrent;
        }
        _applyRustSpeech('ordinary', {
          'key': eventKey,
          'body': cleaned,
          'dedupe': dedupeKey,
          'windowMs': dedupeWindow.inMilliseconds,
          'opaque': ref,
          'interrupt': interrupt,
          'preserveCritical': preserveCriticalEew,
          'delayMs': delay.inMilliseconds,
        });
      }
      await _rustStopAwait;
      return;
    }
    if (_requiresRustQueue) return;

    if (dedupeKey != null && dedupeWindow > Duration.zero) {
      final now = DateTime.now();
      _pruneDedupeKeys(now);
      final last = _lastSpokenAt[dedupeKey];
      if (last != null &&
          now.difference(last.at) < dedupeWindow &&
          (eewKind == null || last.text == cleaned)) {
        return;
      }
      _lastSpokenAt[dedupeKey] = (
        at: now,
        text: eewKind == null ? null : cleaned,
      );
    }

    if (interrupt) {
      if (preserveCriticalEew) {
        _queue.removeWhere((job) => !job.isCriticalEew);
      } else {
        _queue.clear();
      }
      _generation++;
      _activeJob?.cancel();
      _cancelActiveDelay();
    }

    final replacesPlayingEew =
        eewEventKey != null &&
        _activeJob?.eewEventKey == eewEventKey &&
        _activeJob?.playbackStarted == true;
    final job = _TtsJob(
      text: cleaned,
      delay: replacesPlayingEew ? Duration.zero : delay,
      interrupt: interrupt,
      eewEventKey: eewEventKey,
      eventKey: eventKey,
      isCurrent: isCurrent,
      eewKind: eewKind,
      expiresAt: eewKind == null
          ? null
          : DateTime.now().add(
              eewKind == EewSpeechKind.update
                  ? const Duration(seconds: 12)
                  : const Duration(seconds: 30),
            ),
    );
    if (eewKind != null && eewEventKey != null) {
      _queueEewJob(job);
    } else if (interrupt) {
      _queue.addFirst(job);
    } else {
      _queue.add(job);
    }
    if (interrupt || (eewKind != null && _activeJob?.obsolete == true)) {
      await _stopActivePlayback();
    }
    unawaited(_processQueue());
  }

  void _pruneDedupeKeys(DateTime now) {
    _lastSpokenAt.removeWhere(
      (_, entry) => now.difference(entry.at) >= _dedupeEntryTtl,
    );
    if (_lastSpokenAt.length <= _dedupeEntryLimit) return;
    final oldest = _lastSpokenAt.entries.toList()
      ..sort((a, b) => a.value.at.compareTo(b.value.at));
    final removeCount = _lastSpokenAt.length - _dedupeEntryLimit;
    for (var i = 0; i < removeCount; i++) {
      _lastSpokenAt.remove(oldest[i].key);
    }
  }

  @visibleForTesting
  int get dedupeCacheSize =>
      _rustQueue == null ? _lastSpokenAt.length : _rustDedupeCount;

  bool get _hasCriticalEewSpeech =>
      (_activeJob?.isCriticalEew == true && _activeJob?.obsolete != true) ||
      _queue.any((job) => job.isCriticalEew);

  void _queueEewJob(_TtsJob job) {
    final key = job.eewEventKey;
    _queue.removeWhere(
      (pending) =>
          pending.eewEventKey == key &&
          (job.isCriticalEew || pending.eewKind == EewSpeechKind.update),
    );
    if (!job.isCriticalEew) {
      for (final pending in _queue) {
        if (pending.eewEventKey == key && pending.isCriticalEew) {
          pending.text = job.text;
          return;
        }
      }
      if (_activeJob?.eewEventKey == key &&
          _activeJob?.isCriticalEew == true &&
          _activeJob?.playbackStarted == false) {
        _activeJob!.text = job.text;
        return;
      }
      if (_activeJob?.eewEventKey == key) {
        _activeJob!.cancel();
        _cancelActiveDelay();
      }
    } else if (_activeJob?.eewEventKey == key) {
      _activeJob!.cancel();
      _cancelActiveDelay();
    } else if (_activeJob != null && !_activeJob!.isCriticalEew) {
      _activeJob!.cancel();
      _cancelActiveDelay();
    }

    final pending = _queue.toList();
    final insertAt = pending.indexWhere(
      (other) => other.priority > job.priority,
    );
    if (insertAt < 0) {
      _queue.add(job);
    } else {
      pending.insert(insertAt, job);
      _queue
        ..clear()
        ..addAll(pending);
    }
  }

  void discardEew(String eventKey) {
    if (_rustQueue != null) {
      _applyRustSpeech('discard-report', {'key': eventKey});
      return;
    }
    if (_requiresRustQueue) return;
    _queue.removeWhere((job) => job.eewEventKey == eventKey);
    if (_activeJob?.eewEventKey != eventKey) return;
    _activeJob!.cancel();
    _cancelActiveDelay();
    unawaited(_stopActivePlayback());
  }

  void discardEvent(String eventKey) {
    if (_rustQueue != null) {
      _applyRustSpeech('discard-ordinary', {'key': eventKey});
      return;
    }
    if (_requiresRustQueue) return;
    _queue.removeWhere((job) => job.eventKey == eventKey);
    if (_activeJob?.eventKey != eventKey) return;
    _activeJob!.cancel();
    _cancelActiveDelay();
    unawaited(_stopActivePlayback());
  }

  void _cancelActiveDelay() {
    if (_activeDelayCanceled?.isCompleted == false) {
      _activeDelayCanceled!.complete();
    }
  }

  Future<void> _stopActivePlayback() async {
    if (_activeJob?.playbackStarted != true) return;
    final pendingStop = _playbackStopFuture;
    if (pendingStop != null) {
      await pendingStop;
      return;
    }
    final stop = _stopActivePlaybackBackend();
    _playbackStopFuture = stop;
    try {
      await stop;
    } finally {
      if (identical(_playbackStopFuture, stop)) _playbackStopFuture = null;
    }
  }

  Future<void> _stopActivePlaybackBackend() async {
    final fakeStop = stopPlaybackOverrideForTest;
    if (fakeStop != null) {
      await fakeStop();
      return;
    }
    if (gptSovitsEnabled) {
      _gptSovitsGeneration++;
      if (_gptSovitsPlaybackCanceled?.isCompleted == false) {
        _gptSovitsPlaybackCanceled!.complete();
      }
      await _gptSovitsPlayer?.stop();
    } else if (_isWindows) {
      _windowsGeneration++;
      await NativeWindowsTts.cancelActive();
      if (_windowsPlaybackCanceled?.isCompleted == false) {
        _windowsPlaybackCanceled!.complete();
      }
      await _windowsTtsPlayer?.stop();
    } else if (_engineReady) {
      await _safeTtsCall(() => _flutterTts.stop());
    }
  }

  Future<void> stop() async {
    if (_rustQueue != null) {
      _applyRustSpeech('stop', const {});
      final pendingStop = _rustStopAwait;
      if (pendingStop != null) {
        await pendingStop;
        return;
      }
      // Legacy stop() still calls the system plugin stop when the engine is
      // ready even if no playback ticket is active. Keep that observable
      // plugin call for the idle (or delayed-pending) shared queue path.
      if (_engineReady) {
        await _safeTtsCall(() => _flutterTts.stop());
      }
      await _gptSovitsPlayer?.stop();
      await _windowsTtsPlayer?.stop();
      return;
    }
    if (_requiresRustQueue) return;
    _queue.clear();
    _generation++;
    _activeJob?.cancel();
    _cancelActiveDelay();
    _gptSovitsGeneration++;
    _windowsGeneration++;
    await NativeWindowsTts.cancelActive();
    if (_gptSovitsPlaybackCanceled?.isCompleted == false) {
      _gptSovitsPlaybackCanceled!.complete();
    }
    if (_windowsPlaybackCanceled?.isCompleted == false) {
      _windowsPlaybackCanceled!.complete();
    }
    _windowsPlaybackCanceled = null;
    if (_engineReady) {
      await _safeTtsCall(() => _flutterTts.stop());
    }
    await _gptSovitsPlayer?.stop();
    await _windowsTtsPlayer?.stop();
  }

  Future<List<TtsVoiceOption>> _loadWindowsVoices() async {
    await checkWindowsSystemVoice();
    return _voices;
  }

  /// Queries the same System.Speech engine used by Windows playback.
  /// The UI's synthetic "system default" option is never proof of a voice.
  Future<SystemVoiceAvailability> checkWindowsSystemVoice() async {
    try {
      final result = await NativeWindowsTts.probe();
      final state = switch (result['state']) {
        'available' => SystemVoiceState.available,
        'unavailable' => SystemVoiceState.unavailable,
        _ => SystemVoiceState.checkFailed,
      };
      if (state == SystemVoiceState.checkFailed) {
        return SystemVoiceAvailability(
          state,
          diagnostic: result['message']?.toString(),
        );
      }
      final list = result['voices'] as List;
      final parsed = <TtsVoiceOption>[TtsVoiceOption.systemDefault];
      for (final item in list) {
        if (item is! Map) continue;
        final name = item['name']?.toString() ?? '';
        final locale = item['culture']?.toString();
        if (name.isEmpty) continue;
        parsed.add(
          TtsVoiceOption(
            id: _voiceId(name, locale),
            label: locale == null || locale.isEmpty ? name : '$name ($locale)',
            name: name,
            locale: locale,
          ),
        );
      }
      parsed.sort(_sortVoice);
      _voices = parsed;
      return SystemVoiceAvailability(
        state,
        diagnostic: result['message']?.toString(),
      );
    } catch (e) {
      debugPrint('[TTS] Windows voice detection failed: $e');
      return SystemVoiceAvailability(
        SystemVoiceState.checkFailed,
        diagnostic: e.toString(),
      );
    }
  }

  Future<void> _speakViaWindowsSapi(String text) async {
    final generation = _windowsGeneration;
    if (generation != _windowsGeneration || !enabled) return;

    File? file;
    StreamSubscription<void>? completionSubscription;
    Completer<void>? playbackCanceled;
    try {
      final dir = await getTemporaryDirectory();
      if (generation != _windowsGeneration) return;
      file = File(
        '${dir.path}/rq_windows_tts_${DateTime.now().microsecondsSinceEpoch}.wav',
      );
      await NativeWindowsTts.synthesize(
        text: text,
        file: file.path,
        rate: _windowsRate(),
        volume: (volume.clamp(0.0, 1.0) * 100).round(),
        voice: _selectedVoice()?.name ?? '',
      );
      if (generation != _windowsGeneration || !await file.exists()) return;

      _windowsTtsPlayer ??= AudioPlayer();
      final player = _windowsTtsPlayer!;
      final playbackFinished = Completer<void>();
      playbackCanceled = Completer<void>();
      _windowsPlaybackCanceled = playbackCanceled;
      completionSubscription = player.onPlayerComplete.listen((_) {
        if (!playbackFinished.isCompleted) playbackFinished.complete();
      });
      await player.play(DeviceFileSource(file.path));
      if (generation != _windowsGeneration) {
        await player.stop();
        return;
      }
      await Future.any([playbackFinished.future, playbackCanceled.future])
          .timeout(const Duration(minutes: 5), onTimeout: () {});
      if (!playbackFinished.isCompleted && !playbackCanceled.isCompleted) {
        await player.stop();
      }
    } catch (e) {
      debugPrint('[TTS] Windows SAPI error: $e');
    } finally {
      await completionSubscription?.cancel();
      if (file != null && await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }
      if (identical(_windowsPlaybackCanceled, playbackCanceled)) {
        _windowsPlaybackCanceled = null;
      }
    }
  }

  Future<void> _speakViaGptSovits(String text) async {
    final generation = _gptSovitsGeneration;
    if (generation != _gptSovitsGeneration || !enabled) return;

    File? file;
    StreamSubscription<void>? completionSubscription;
    final playbackCanceled = Completer<void>();
    _gptSovitsPlaybackCanceled = playbackCanceled;
    try {
      final normalizedText = _normalizeGptSovitsText(text);
      final resp = await Future.any<http.Response?>([
        _requestGptSovitsAudio(
          url: gptSovitsUrl,
          text: normalizedText,
          refAudioPath: gptSovitsRefAudioPath,
          promptText: gptSovitsPromptText,
          timeout: const Duration(seconds: 30),
        ),
        playbackCanceled.future.then((_) => null),
      ]);
      if (resp == null) return;
      if (!_looksLikeAudio(resp)) return;
      if (generation != _gptSovitsGeneration || playbackCanceled.isCompleted) {
        return;
      }

      final dir = await getTemporaryDirectory();
      file = File(
        '${dir.path}/rq_gpt_sovits_${DateTime.now().microsecondsSinceEpoch}.wav',
      );
      await file.writeAsBytes(resp.bodyBytes);
      if (generation != _gptSovitsGeneration || playbackCanceled.isCompleted) {
        return;
      }

      _gptSovitsPlayer ??= AudioPlayer();
      final player = _gptSovitsPlayer!;
      final playbackFinished = Completer<void>();
      completionSubscription = player.onPlayerComplete.listen((_) {
        if (!playbackFinished.isCompleted) playbackFinished.complete();
      });
      await player.play(DeviceFileSource(file.path));
      if (generation != _gptSovitsGeneration) {
        await player.stop();
        return;
      }
      await Future.any([playbackFinished.future, playbackCanceled.future])
          .timeout(const Duration(minutes: 5), onTimeout: () {});
      if (!playbackFinished.isCompleted && !playbackCanceled.isCompleted) {
        await player.stop();
      }
    } catch (e) {
      debugPrint('[GPT-SoVITS] error: $e');
    } finally {
      await completionSubscription?.cancel();
      if (file != null && await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }
      if (identical(_gptSovitsPlaybackCanceled, playbackCanceled)) {
        _gptSovitsPlaybackCanceled = null;
      }
    }
  }

  Future<http.Response?> _requestGptSovitsAudio({
    required String url,
    required String text,
    required String refAudioPath,
    required String promptText,
    required Duration timeout,
  }) async {
    final endpoints = _lastGptSovitsEndpoint == 'root'
        ? const ['root', 'tts']
        : const ['tts', 'root'];
    for (final endpoint in endpoints) {
      final uri = _buildGptSovitsUri(
        url: url,
        endpoint: endpoint,
        text: text,
        refAudioPath: refAudioPath,
        promptText: promptText,
      );
      final resp = await http.get(uri).timeout(timeout);
      if (resp.statusCode == 200) {
        if (_looksLikeAudio(resp)) {
          _lastGptSovitsEndpoint = endpoint;
          return resp;
        }
        debugPrint(
          '[GPT-SoVITS] $endpoint returned non-audio: '
          '${resp.headers['content-type'] ?? 'unknown'}',
        );
        continue;
      }
      debugPrint(
        '[GPT-SoVITS] $endpoint HTTP ${resp.statusCode}: ${resp.body}',
      );
      if (resp.statusCode != 404) {
        return null;
      }
    }
    return null;
  }

  Uri _buildGptSovitsUri({
    required String url,
    required String endpoint,
    required String text,
    required String refAudioPath,
    required String promptText,
  }) {
    final normalized = url.trim().replaceAll(RegExp(r'/+$'), '');
    final path = endpoint == 'root' ? normalized : '$normalized/tts';
    return Uri.parse(path).replace(
      queryParameters: {
        'text': text,
        'text_lang': 'zh',
        if (refAudioPath.trim().isNotEmpty)
          'ref_audio_path': refAudioPath.trim(),
        'prompt_lang': 'zh',
        if (promptText.trim().isNotEmpty) 'prompt_text': promptText.trim(),
        'text_split_method': 'cut5',
        'batch_size': '1',
        'media_type': 'wav',
        'streaming_mode': 'false',
      },
    );
  }

  bool _looksLikeAudio(http.Response resp) {
    final contentType = (resp.headers['content-type'] ?? '').toLowerCase();
    if (contentType.contains('audio') ||
        contentType.contains('wav') ||
        contentType.contains('octet-stream')) {
      return true;
    }
    final bytes = resp.bodyBytes;
    if (bytes.length < 4) return false;
    final b0 = bytes[0];
    final b1 = bytes[1];
    final b2 = bytes[2];
    final b3 = bytes[3];
    return (b0 == 0x52 && b1 == 0x49 && b2 == 0x46 && b3 == 0x46) ||
        (b0 == 0x49 && b1 == 0x44 && b2 == 0x33) ||
        (b0 == 0xff && (b1 & 0xe0) == 0xe0) ||
        (b0 == 0x4f && b1 == 0x67 && b2 == 0x67 && b3 == 0x53);
  }

  Future<void> _ensureInitialized() async {
    if (!_initialized) {
      await init();
    }
  }

  Future<void> _rustCountdown(String key, int? seconds) async {
    if (!countdownEnabled) return;
    await _ensureInitialized();
    _applyRustSpeech(seconds == null ? 'arrival' : 'countdown', {
      'key': key,
      'seconds': seconds,
    });
    await _rustStopAwait;
  }

  Map<String, dynamic> _rustStep(
    String operation,
    Map<String, dynamic> inputs,
  ) {
    final request = {
      'wallMs': clock.now().millisecondsSinceEpoch,
      'monoMs': _rustNow,
      'settings': {
        'enabled': enabled,
        'event': eventEnabled,
        'update': updateEnabled,
        'countdown': countdownEnabled,
      },
      ...inputs,
    };
    final override = rustStepOverrideForTest;
    if (override != null) return override(operation, request);
    return _rustQueue!.step(operation, request);
  }

  void _applyRustSpeech(String operation, Map<String, dynamic> inputs) {
    final result = _rustStep(operation, inputs);
    _rustTimer?.cancel();
    final deadline = result['deadline'] as int?;
    if (deadline != null) {
      final wait = deadline - _rustNow;
      _rustTimer = Timer(
        Duration(milliseconds: wait < 0 ? 0 : wait),
        () => _applyRustSpeech('tick', const {}),
      );
    }
    speakingNotifier.value = result['busy'] as bool;
    _rustDedupeCount = result['dedupeCount'] as int;
    final refs = (result['liveOpaque'] as List).cast<int>().toSet();
    _rustCurrentChecks.removeWhere((key, value) => !refs.contains(key));
    for (final raw in result['intents'] as List) {
      final intent = raw as Map;
      final ticket = intent['ticket'] as int;
      if (intent['intent'] == 'stop') {
        final active = _rustPlayback;
        if (active?.ticket != ticket) {
          throw StateError('Rust TTS issued stop for a non-current ticket');
        }
        active!.job.cancel();
        final stop = _stopRustSpeech(ticket);
        _rustStopAwait = stop;
        unawaited(
          stop.whenComplete(() {
            if (identical(_rustStopAwait, stop)) _rustStopAwait = null;
          }),
        );
      } else {
        final job = _TtsJob(
          text: intent['body'] as String,
          interrupt: intent['interrupt'] as bool,
          isCurrent: _rustCurrentChecks[intent['opaque']],
        );
        job.playbackStarted = true;
        _rustPlayback = (ticket: ticket, job: job);
        unawaited(_playRustSpeech(ticket, job));
      }
    }
  }

  Future<void> _stopRustSpeech(int ticket) async {
    try {
      await _stopActivePlaybackBackend();
    } catch (error) {
      debugPrint('TTS: stop failed: $error');
    } finally {
      if (_rustPlayback?.ticket == ticket) _rustPlayback = null;
      _applyRustSpeech('stopped', {'ticket': ticket});
    }
  }

  Future<void> _playRustSpeech(int ticket, _TtsJob job) async {
    try {
      if (job.isCurrent?.call() != false) {
        await _playJob(job);
      } else {
        // Keep callbacks out of the synchronous Rust dispatcher.
        await Future<void>.value();
      }
    } catch (error) {
      debugPrint('TTS: playback failed: $error');
    } finally {
      if (!job.obsolete && _rustPlayback?.ticket == ticket) {
        _rustPlayback = null;
        _applyRustSpeech('completed', {'ticket': ticket});
      }
    }
  }

  Future<void> _processQueue() async {
    if (_processing) return;
    _processing = true;
    speakingNotifier.value = true;
    try {
      while (_queue.isNotEmpty) {
        final pendingStop = _playbackStopFuture;
        if (pendingStop != null) await pendingStop;
        final job = _queue.removeFirst();
        final generation = _generation;
        _activeJob = job;
        try {
          if (job.delay > Duration.zero) {
            final canceled = Completer<void>();
            _activeDelayCanceled = canceled;
            await Future.any([
              Future<void>.delayed(job.delay),
              canceled.future,
            ]);
            if (identical(_activeDelayCanceled, canceled)) {
              _activeDelayCanceled = null;
            }
          }
          if (generation != _generation ||
              !enabled ||
              job.obsolete ||
              job.isCurrent?.call() == false ||
              (job.expiresAt != null &&
                  DateTime.now().isAfter(job.expiresAt!))) {
            continue;
          }
          job.playbackStarted = true;
          final canceled = Completer<void>();
          job.playbackCanceled = canceled;
          await Future.any([_playJob(job), canceled.future]);
        } finally {
          job.playbackCanceled = null;
          if (identical(_activeJob, job)) _activeJob = null;
        }
      }
    } finally {
      _processing = false;
      speakingNotifier.value = false;
    }
  }

  Future<void> _playJob(_TtsJob job) async {
    if (gptSovitsEnabled) {
      await _speakViaGptSovits(job.text);
      return;
    }
    if (_isWindows) {
      await (windowsSpeechOverrideForTest?.call(job.text) ??
          _speakViaWindowsSapi(job.text));
      return;
    }
    await _ensureEngineReady();
    if (!_engineReady || job.obsolete) return;
    if (job.interrupt) {
      await _safeTtsCall(() => _flutterTts.stop());
    }
    await _applyEngineConfig();
    if (job.obsolete) return;
    if (!_isAndroid) {
      await _safeTtsCall(() => _flutterTts.speak(job.text));
      return;
    }
    // Android may lose the terminal callback entirely. Bound the wait for
    // short alerts and allow longer messages up to the audio backend limit.
    final budget = Duration(seconds: (15 + job.text.runes.length).clamp(30, 300));
    final canceled = job.playbackCanceled ??= Completer<void>();
    try {
      await Future.any<void>([
        _flutterTts.speak(job.text).then<void>((_) {}),
        canceled.future,
      ]).timeout(budget);
    } on TimeoutException {
      // Never let a timer belonging to a canceled job stop its successor.
      if (!job.obsolete) {
        debugPrint('[TTS] Android speech timed out after $budget');
        await _safeTtsCall(() => _flutterTts.stop());
      }
    } catch (error) {
      debugPrint('[TTS] Android speech failed: $error');
    }
  }

  Future<void> _ensureEngineReady() async {
    if (_engineReady) return;
    try {
      await _flutterTts
          .awaitSpeakCompletion(true)
          .timeout(const Duration(seconds: 5));
      _engineReady = true;
    } catch (e) {
      debugPrint('[TTS] init error: $e');
    }
  }

  Future<void> _applyEngineConfig() async {
    await _ensureEngineReady();
    if (!_engineReady) return;

    await _safeTtsCall(() => _flutterTts.setLanguage('zh-CN'));
    await _safeTtsCall(
      () => _flutterTts.setSpeechRate(speechRate.clamp(0.1, 1.0)),
    );
    await _safeTtsCall(() => _flutterTts.setPitch(pitch.clamp(0.5, 2.0)));
    await _safeTtsCall(() => _flutterTts.setVolume(volume.clamp(0.0, 1.0)));

    final voice = _selectedVoice();
    if (voice != null && voice.id.isNotEmpty) {
      final payload = <String, String>{'name': voice.name};
      if (voice.locale != null && voice.locale!.isNotEmpty) {
        payload['locale'] = voice.locale!;
      }
      await _safeTtsCall(() => _flutterTts.setVoice(payload));
    }

    if (!kIsWeb && Platform.isIOS) {
      await _safeTtsCall(
        () => _flutterTts.setIosAudioCategory(
          IosTextToSpeechAudioCategory.playback,
          [IosTextToSpeechAudioCategoryOptions.defaultToSpeaker],
        ),
      );
    }
  }

  TtsVoiceOption? _selectedVoice() {
    if (voiceId.isNotEmpty) {
      for (final voice in _voices) {
        if (voice.id == voiceId) return voice;
      }
    }

    const preferredNames = [
      'xiaoxiao',
      'xiaoyi',
      'huihui',
      'yaoyao',
      'hanhan',
      'kang',
    ];
    for (final preferredName in preferredNames) {
      for (final voice in _voices) {
        if (voice.name.toLowerCase().contains(preferredName)) {
          return voice;
        }
      }
    }
    for (final voice in _voices) {
      if (_isChineseVoice(voice)) return voice;
    }
    return null;
  }

  Future<void> _safeTtsCall(Future<dynamic> Function() action) async {
    try {
      final pending = action();
      // A failed engine must not block the queue in configuration or stop.
      await (_isAndroid ? pending.timeout(const Duration(seconds: 5)) : pending);
    } catch (e) {
      debugPrint('[TTS] platform error: $e');
    }
  }

  int _windowsRate() {
    final normalized = ((speechRate.clamp(0.1, 1.0) - 0.55) / 0.45) * 10;
    return normalized.round().clamp(-6, 8);
  }

  static int _sortVoice(TtsVoiceOption a, TtsVoiceOption b) {
    if (a.id.isEmpty) return -1;
    if (b.id.isEmpty) return 1;
    final aCn = _isChineseVoice(a);
    final bCn = _isChineseVoice(b);
    if (aCn != bCn) return aCn ? -1 : 1;
    return a.label.compareTo(b.label);
  }

  static String _voiceId(String name, String? locale) {
    return '$name|${locale ?? ''}';
  }

  static bool _isChineseVoice(TtsVoiceOption voice) {
    final haystack = '${voice.name} ${voice.locale ?? ''}'.toLowerCase();
    return haystack.contains('zh') ||
        haystack.contains('cn') ||
        haystack.contains('huihui') ||
        haystack.contains('xiaoxiao') ||
        haystack.contains('xiaoyi') ||
        haystack.contains('yaoyao') ||
        haystack.contains('hanhan') ||
        haystack.contains('kang');
  }

  static String _cleanText(String text) {
    return text
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'[|]+'), ',')
        .trim();
  }

  static String _normalizeGptSovitsText(String text) {
    var normalized = text
        .replaceAll(RegExp(r'^[\s,，。.!！?？、；;：:]+'), '')
        .replaceAllMapped(_gptSovitsAcronymPattern, (match) {
          final prefix = match.group(1) ?? '';
          final token = (match.group(2) ?? '').toUpperCase();
          return '$prefix${_gptSovitsAcronymReadings[token] ?? token}';
        })
        .replaceAllMapped(RegExp(r'(-?\d+)\.(\d+)'), (match) {
          final integer = match.group(1) ?? '';
          final fraction = match.group(2) ?? '';
          if (integer.isEmpty || fraction.isEmpty) return match.group(0)!;
          return '${_numberToChinese(integer)}点${_digitsToChinese(fraction)}';
        });
    normalized = normalized.replaceAll(RegExp(r'\s+'), ' ').trim();
    return normalized;
  }

  static final RegExp _gptSovitsAcronymPattern = RegExp(
    r'(^|[^A-Za-z0-9])(EMSC|GFZ)(?=$|[^A-Za-z0-9])',
    caseSensitive: false,
  );

  static const Map<String, String> _gptSovitsAcronymReadings = {
    'EMSC': '\u6b27\u6d32\u5730\u4e2d\u6d77\u5730\u9707\u4e2d\u5fc3',
    'GFZ': '\u5fb7\u56fd\u5730\u5b66\u7814\u7a76\u4e2d\u5fc3',
  };

  static String _numberToChinese(String value) {
    if (value.isEmpty) return '';
    final negative = value.startsWith('-');
    final digits = negative ? value.substring(1) : value;
    final parsed = int.tryParse(digits);
    if (parsed == null) return _digitsToChinese(digits);
    if (parsed == 0) return negative ? '负零' : '零';

    const units = ['', '十', '百', '千'];
    const bigUnits = ['', '万', '亿'];
    final groups = <String>[];
    var n = parsed;
    while (n > 0) {
      groups.add(_fourDigitGroupToChinese(n % 10000, units));
      n ~/= 10000;
    }

    final parts = <String>[];
    for (var i = groups.length - 1; i >= 0; i--) {
      final group = groups[i];
      if (group.isEmpty) {
        if (parts.isNotEmpty && parts.last != '零') parts.add('零');
        continue;
      }
      parts.add('$group${bigUnits[i]}');
      if (i > 0 && groups[i - 1].isNotEmpty) {
        final lower = parsed ~/ _powInt(10000, i - 1) % 10000;
        if (lower > 0 && lower < 1000) parts.add('零');
      }
    }

    var result = parts.join();
    result = result
        .replaceAll(RegExp(r'零+'), '零')
        .replaceAll(RegExp(r'零$'), '');
    if (result.startsWith('一十')) result = result.substring(1);
    return negative ? '负$result' : result;
  }

  static String _fourDigitGroupToChinese(int value, List<String> units) {
    if (value <= 0) return '';
    final chars = value.toString().split('');
    final parts = <String>[];
    for (var i = 0; i < chars.length; i++) {
      final digit = int.parse(chars[i]);
      final unitIndex = chars.length - i - 1;
      if (digit == 0) {
        if (parts.isNotEmpty && parts.last != '零') parts.add('零');
        continue;
      }
      parts.add('${_digitToChinese(digit)}${units[unitIndex]}');
    }
    return parts.join().replaceAll(RegExp(r'零$'), '');
  }

  static int _powInt(int base, int exponent) {
    var result = 1;
    for (var i = 0; i < exponent; i++) {
      result *= base;
    }
    return result;
  }

  static String _digitsToChinese(String value) {
    return value.split('').map((char) {
      final digit = int.tryParse(char);
      return digit == null ? char : _digitToChinese(digit);
    }).join();
  }

  static String _digitToChinese(int digit) {
    const digits = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];
    if (digit < 0 || digit > 9) return digit.toString();
    return digits[digit];
  }
}
