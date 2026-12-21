import 'sources/api_json_decoder.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/platform_info.dart';
import '../models/obs_automation_builtin_presets.dart';
import '../models/obs_automation_preset.dart';
import 'obs_automation_input_service.dart';
import 'obs_automation_condition_evaluator.dart';
import 'obs_automation_runner.dart';
import 'obs_connection_preferences_planner.dart';
import 'obs_websocket_service.dart';

const obsAutomationPresetsPreferenceKey = 'obs_automation_presets_v1';

abstract interface class ObsPrefsStore {
  bool? getBool(String key);
  String? getString(String key);
  int? getInt(String key);
  Future<bool> setBool(String key, bool value);
  Future<bool> setString(String key, String value);
  Future<bool> setInt(String key, int value);
}

final class _SharedObsPrefsStore implements ObsPrefsStore {
  const _SharedObsPrefsStore(this._prefs);
  final SharedPreferences _prefs;
  @override
  bool? getBool(String key) => _prefs.getBool(key);
  @override
  String? getString(String key) => _prefs.getString(key);
  @override
  int? getInt(String key) => _prefs.getInt(key);
  @override
  Future<bool> setBool(String key, bool value) => _prefs.setBool(key, value);
  @override
  Future<bool> setString(String key, String value) =>
      _prefs.setString(key, value);
  @override
  Future<bool> setInt(String key, int value) => _prefs.setInt(key, value);
}

/// All effects mandatory: the test fixture never falls back to app settings.
final class ObsConnectionPrefsFixture {
  const ObsConnectionPrefsFixture({
    required this.openPrefs,
    required this.readPassword,
    required this.writePassword,
    required this.deletePassword,
    required this.connect,
    required this.disconnect,
  });
  final Future<ObsPrefsStore> Function() openPrefs;
  final Future<String?> Function() readPassword;
  final Future<void> Function(String) writePassword;
  final Future<void> Function() deletePassword;
  final Future<void> Function(ObsConnectionConfig) connect;
  final Future<void> Function() disconnect;
}

class ObsAutomationRuntimeService {
  ObsAutomationRuntimeService._({
    ObsAutomationActionExecutor? executor,
    bool? rustRecordingBrokerForTest,
    bool? rustScalarConditionsForTest,
    bool? rustDynamicComparisonForTest,
    bool? rustInputFieldsForTest,
    bool? rustTemplatesForTest,
    bool? rustStackPlanningForTest,
    bool? rustProgramCursorForTest,
    bool? rustExpressionOpsForTest,
    bool? rustExpressionTreeForTest,
    bool? rustVariableScopesForTest,
    bool? rustVariableValuesForTest,
    bool? rustSourceSelectorForTest,
    bool? rustClassificationForTest,
    bool? rustSameEarthquakeForTest,
    bool? rustStationConditionsForTest,
    bool? rustOncePerEventForTest,
    bool? rustHostWaitQueueForTest,
    bool? rustHostDelayForTest,
    DateTime Function()? clockForTest,
    bool testOnlyNoConnection = false,
    bool? rustConnectionPrefsForTest,
    ObsConnectionPrefsFixture? connectionPrefsFixture,
  }) : _testOnlyNoConnection = testOnlyNoConnection,
       _connectionPrefsFixture = connectionPrefsFixture,
       _connectionPrefs = ObsConnectionPreferencesPlanner(
         useRustCandidate:
             rustConnectionPrefsForTest ?? (!kIsWeb && Platform.isWindows),
       ) {
    final windows = !kIsWeb && Platform.isWindows;
    final useBroker = rustRecordingBrokerForTest ?? windows;
    // Windows can use the shared owner without selecting another interpreter.
    // Preset reload and non-migrated interpreter operations still use the runner.
    final allowExperimentalRuleInterpreter = !windows || !useBroker;
    runner = ObsAutomationRunner(
      inputService: ObsAutomationInputService(),
      actionExecutor: executor ?? ObsWebSocketActionExecutor(obs),
      now: clockForTest,
      useRustRecordingBroker: useBroker,
      useRustOncePerEvent: rustOncePerEventForTest ?? (windows && useBroker),
      useRustHostWaitQueue: rustHostWaitQueueForTest ?? windows,
      useRustHostDelay: rustHostDelayForTest ?? windows,
      useRustStackPlanning: rustStackPlanningForTest ?? windows,
      useRustProgramCursor:
          rustProgramCursorForTest ??
          (windows && useBroker && rustStackPlanningForTest != false),
      useRustVariableScopes:
          rustVariableScopesForTest ?? (windows && useBroker),
      useRustVariableValues:
          rustVariableValuesForTest ?? (windows && useBroker),
      evaluator: ObsAutomationConditionEvaluator(
        useRustScalarConditions: rustScalarConditionsForTest ?? windows,
        useRustDynamicComparison: rustDynamicComparisonForTest ?? windows,
        useRustInputFields: rustInputFieldsForTest ?? windows,
        useRustTemplates: rustTemplatesForTest ?? windows,
        useRustExpressionOps: rustExpressionOpsForTest ?? windows,
        useRustExpressionTree: rustExpressionTreeForTest ?? windows,
        useRustSourceSelector: rustSourceSelectorForTest ?? windows,
        useRustClassification: rustClassificationForTest ?? windows,
        useRustSameEarthquake: rustSameEarthquakeForTest ?? windows,
        useRustStationConditions: rustStationConditionsForTest ?? windows,
        onScalarConditionError: (error) {
          _scalarConditionError = 'Rust OBS 条件求值不可用: $error';
          _publishCapabilityStatus(runner.recordingBrokerError);
        },
      ),
      useRustGlobalQuake:
          allowExperimentalRuleInterpreter &&
          const bool.fromEnvironment('RQ_OBS_RUST_GLOBALQUAKE'),
      useRustSasmex:
          allowExperimentalRuleInterpreter &&
          const bool.fromEnvironment('RQ_OBS_RUST_SASMEX'),
      useRustCeaCenc:
          allowExperimentalRuleInterpreter &&
          const bool.fromEnvironment('RQ_OBS_RUST_CEA_CENC'),
      useRustCwa:
          allowExperimentalRuleInterpreter &&
          const bool.fromEnvironment('RQ_OBS_RUST_CWA'),
      useRustJma:
          allowExperimentalRuleInterpreter &&
          const bool.fromEnvironment('RQ_OBS_RUST_JMA'),
      onRecordingBrokerStatus: _publishCapabilityStatus,
    );
  }

  @visibleForTesting
  factory ObsAutomationRuntimeService.forTesting({
    required ObsAutomationActionExecutor executor,
    bool? rustRecordingBroker,
    bool? rustScalarConditions,
    bool? rustDynamicComparison,
    bool? rustInputFields,
    bool? rustTemplates,
    bool? rustStackPlanning,
    bool? rustProgramCursor,
    bool? rustExpressionOps,
    bool? rustExpressionTree,
    bool? rustVariableScopes,
    bool? rustVariableValues,
    bool? rustSourceSelector,
    bool? rustClassification,
    bool? rustSameEarthquake,
    bool? rustStationConditions,
    bool? rustOncePerEvent,
    bool? rustHostWaitQueue,
    bool? rustHostDelay,
    DateTime Function()? now,
    bool rustConnectionPrefsForTest = false,
  }) => ObsAutomationRuntimeService._(
    executor: executor,
    rustRecordingBrokerForTest: rustRecordingBroker,
    rustScalarConditionsForTest: rustScalarConditions,
    rustDynamicComparisonForTest: rustDynamicComparison,
    rustInputFieldsForTest: rustInputFields,
    rustTemplatesForTest: rustTemplates,
    rustStackPlanningForTest: rustStackPlanning,
    rustProgramCursorForTest: rustProgramCursor,
    rustExpressionOpsForTest: rustExpressionOps,
    rustExpressionTreeForTest: rustExpressionTree,
    rustVariableScopesForTest: rustVariableScopes,
    rustVariableValuesForTest: rustVariableValues,
    rustSourceSelectorForTest: rustSourceSelector,
    rustClassificationForTest: rustClassification,
    rustSameEarthquakeForTest: rustSameEarthquake,
    rustStationConditionsForTest: rustStationConditions,
    rustOncePerEventForTest: rustOncePerEvent,
    rustHostWaitQueueForTest: rustHostWaitQueue,
    rustHostDelayForTest: rustHostDelay,
    clockForTest: now,
    testOnlyNoConnection: true,
    rustConnectionPrefsForTest: rustConnectionPrefsForTest,
  );

  @visibleForTesting
  factory ObsAutomationRuntimeService.withConnectionPrefsFixture(
    ObsConnectionPrefsFixture fixture, {
    bool? useRustOverride,
  }) => ObsAutomationRuntimeService._(
    connectionPrefsFixture: fixture,
    testOnlyNoConnection: true,
    rustConnectionPrefsForTest: useRustOverride,
  );

  final bool _testOnlyNoConnection;
  final ObsConnectionPreferencesPlanner _connectionPrefs;
  final ObsConnectionPrefsFixture? _connectionPrefsFixture;

  Future<ObsPrefsStore> _openConnectionPrefs() async {
    final fixture = _connectionPrefsFixture;
    if (fixture != null) return fixture.openPrefs();
    return _SharedObsPrefsStore(await SharedPreferences.getInstance());
  }

  void _requireRealConnectionRuntime() {
    if (_testOnlyNoConnection) {
      throw StateError(
        'Isolated OBS runtime cannot access connection settings',
      );
    }
  }

  static final ObsAutomationRuntimeService _instance =
      ObsAutomationRuntimeService._();

  factory ObsAutomationRuntimeService() => _instance;

  static const enabledPreferenceKey = 'obs_websocket_enabled';
  static const hostPreferenceKey = 'obs_websocket_host';
  static const portPreferenceKey = 'obs_websocket_port';
  static const autoReconnectPreferenceKey = 'obs_websocket_auto_reconnect';
  static const defaultHost = '127.0.0.1';
  static const defaultPort = 4455;
  static const _passwordStorageKey = 'obs_websocket_password';

  final ObsWebSocketService obs = ObsWebSocketService();
  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();
  final ValueNotifier<bool> configuredNotifier = ValueNotifier(false);
  final ValueNotifier<String?> presetErrorNotifier = ValueNotifier(null);
  late final ObsAutomationRunner runner;

  String? _scalarConditionError;

  void _publishCapabilityStatus(String? recordingError) {
    final errors = [recordingError, _scalarConditionError].whereType<String>();
    presetErrorNotifier.value = errors.isEmpty ? null : errors.join('\n');
  }

  bool _initialized = false;

  bool get isInitialized => _initialized;

  Future<void> initialize({SharedPreferences? preferences}) async {
    final prefs = preferences ?? await SharedPreferences.getInstance();
    await reloadPresets(preferences: prefs);
    configuredNotifier.value = prefs.getBool(enabledPreferenceKey) ?? false;
    _initialized = true;
    if (configuredNotifier.value && !_testOnlyNoConnection) {
      unawaited(_connectFromPreferences(prefs));
    }
  }

  Future<void> reloadPresets({SharedPreferences? preferences}) async {
    final prefs = preferences ?? await SharedPreferences.getInstance();
    final raw = prefs.getString(obsAutomationPresetsPreferenceKey);
    if (raw == null || raw.trim().isEmpty) {
      runner.configure(const []);
      presetErrorNotifier.value = null;
      return;
    }
    try {
      final decoded = decodeApiJson(raw);
      if (decoded is! Map) throw const FormatException('invalid root');
      final document = ObsAutomationPresetDocument.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      final presets = upgradeBuiltInEewRecordingPresets(document.presets);
      if (!identical(presets, document.presets)) {
        final saved = await prefs.setString(
          obsAutomationPresetsPreferenceKey,
          jsonEncode(ObsAutomationPresetDocument(presets: presets).toJson()),
        );
        if (!saved) throw StateError('OBS preset upgrade could not be saved');
      }
      runner.configure(presets);
      _publishCapabilityStatus(runner.recordingBrokerError);
    } catch (error) {
      runner.configure(const []);
      presetErrorNotifier.value = error.toString();
    }
  }

  Future<void> configureConnection({
    required bool enabled,
    required String host,
    required int port,
    required String password,
    required bool autoReconnect,
  }) async {
    final fixture = _connectionPrefsFixture;
    if (fixture == null) _requireRealConnectionRuntime();
    final trimmedHost = host.trim();
    final plan = _connectionPrefs.save(
      trimmedHostEmpty: trimmedHost.isEmpty,
      port: port,
      enabled: enabled,
      autoReconnect: autoReconnect,
      passwordPresent: password.isNotEmpty,
    );
    final normalizedHost = plan.useDefaultHost ? defaultHost : trimmedHost;
    final normalizedPort = plan.port;
    final prefs = await _openConnectionPrefs();
    await applyObsConnectionPreferenceSave(
      plan,
      writeEnabled: () => prefs.setBool(enabledPreferenceKey, plan.enabled),
      writeHost: () => prefs.setString(hostPreferenceKey, normalizedHost),
      writePort: () => prefs.setInt(portPreferenceKey, normalizedPort),
      writeReconnect: () =>
          prefs.setBool(autoReconnectPreferenceKey, plan.autoReconnect),
      deletePassword:
          fixture?.deletePassword ??
          () => _secureStorage.delete(key: _passwordStorageKey),
      writePassword: () => fixture != null
          ? fixture.writePassword(password)
          : _secureStorage.write(key: _passwordStorageKey, value: password),
      publishConfigured: (flag) => configuredNotifier.value = flag,
      disconnect: fixture?.disconnect ?? obs.disconnect,
      connect: () => (fixture?.connect ?? obs.connect)(
        ObsConnectionConfig.local(
          host: normalizedHost,
          port: normalizedPort,
          password: password,
          autoReconnect: plan.autoReconnect,
        ),
      ),
    );
  }

  Future<ObsAutomationConnectionSettings> loadConnectionSettings() async {
    final fixture = _connectionPrefsFixture;
    if (fixture == null) _requireRealConnectionRuntime();
    _connectionPrefs.checkLoadCapability();
    final prefs = await _openConnectionPrefs();
    String password = '';
    try {
      password =
          (fixture != null
              ? await fixture.readPassword()
              : await _secureStorage.read(key: _passwordStorageKey)) ??
          '';
    } catch (_) {}
    final savedEnabled = prefs.getBool(enabledPreferenceKey);
    final savedHost = prefs.getString(hostPreferenceKey);
    final savedPort = prefs.getInt(portPreferenceKey);
    final savedReconnect = prefs.getBool(autoReconnectPreferenceKey);
    final plan = _connectionPrefs.load(
      hostPresent: savedHost != null,
      port: savedPort,
      enabled: savedEnabled,
      autoReconnect: savedReconnect,
    );
    return ObsAutomationConnectionSettings(
      enabled: plan.enabled,
      host: plan.useDefaultHost ? defaultHost : savedHost!,
      port: plan.port,
      password: password,
      autoReconnect: plan.autoReconnect,
    );
  }

  Future<void> _connectFromPreferences(SharedPreferences prefs) async {
    final settings = await loadConnectionSettings();
    if (!settings.enabled) return;
    try {
      await obs.connect(
        ObsConnectionConfig.local(
          host: settings.host,
          port: settings.port,
          password: settings.password,
          autoReconnect: settings.autoReconnect,
        ),
      );
    } catch (error) {
      debugPrint('OBS automation connection failed: $error');
    }
  }
}

class ObsAutomationConnectionSettings {
  const ObsAutomationConnectionSettings({
    required this.enabled,
    required this.host,
    required this.port,
    required this.password,
    required this.autoReconnect,
  });

  final bool enabled;
  final String host;
  final int port;
  final String password;
  final bool autoReconnect;
}
