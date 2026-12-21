import 'native_obs_automation_policy.dart';

typedef ObsPrefsWrite = Future<dynamic> Function();

/// Apply an already validated save plan. Every external effect is supplied by
/// the caller; synthetic tests do not initialize a preference or secure store.
Future<void> applyObsConnectionPreferenceSave(
  ObsConnectionPreferencePlan plan, {
  required ObsPrefsWrite writeEnabled,
  required ObsPrefsWrite writeHost,
  required ObsPrefsWrite writePort,
  required ObsPrefsWrite writeReconnect,
  required ObsPrefsWrite deletePassword,
  required ObsPrefsWrite writePassword,
  required void Function(bool) publishConfigured,
  required Future<void> Function() connect,
  required Future<void> Function() disconnect,
}) async {
  await Future.wait([
    writeEnabled(),
    writeHost(),
    writePort(),
    writeReconnect(),
  ]);
  if (plan.passwordIntent == 'delete') {
    await deletePassword();
  } else {
    await writePassword();
  }
  publishConfigured(plan.enabled);
  if (plan.effect == 'disconnect') {
    await disconnect();
    return;
  }
  await connect();
}

typedef ObsConnectionPreferencePlan = ({
  bool useDefaultHost,
  int port,
  bool enabled,
  bool autoReconnect,
  String effect,
  String? passwordIntent,
});

/// Pure shape-only boundary. Never handles a URI, host string, or password.
final class ObsConnectionPreferencesPlanner {
  const ObsConnectionPreferencesPlanner({this.useRustCandidate = false});
  final bool useRustCandidate;

  void checkLoadCapability() {
    if (useRustCandidate) {
      // Preflight uses neutral shape before any preference/vault access.
      load(hostPresent: false, port: null, enabled: null, autoReconnect: null);
    }
  }

  ObsConnectionPreferencePlan save({
    required bool trimmedHostEmpty,
    required int port,
    required bool enabled,
    required bool autoReconnect,
    required bool passwordPresent,
  }) {
    if (!useRustCandidate) {
      return (
        useDefaultHost: trimmedHostEmpty,
        port: port.clamp(1, 65535),
        enabled: enabled,
        autoReconnect: autoReconnect,
        effect: enabled ? 'connect' : 'disconnect',
        passwordIntent: passwordPresent ? 'write' : 'delete',
      );
    }
    return _candidate('save', {
      'trimmedHostEmpty': trimmedHostEmpty,
      'port': port,
      'enabled': enabled,
      'autoReconnect': autoReconnect,
      'passwordPresent': passwordPresent,
    }, saving: true);
  }

  ObsConnectionPreferencePlan load({
    required bool hostPresent,
    required int? port,
    required bool? enabled,
    required bool? autoReconnect,
  }) {
    if (!useRustCandidate) {
      final active = enabled ?? false;
      return (
        useDefaultHost: !hostPresent,
        port: port ?? 4455,
        enabled: active,
        autoReconnect: autoReconnect ?? true,
        effect: active ? 'connect' : 'ignore',
        passwordIntent: null,
      );
    }
    return _candidate('load', {
      'hostPresent': hostPresent,
      'port': port,
      'enabled': enabled,
      'autoReconnect': autoReconnect,
    }, saving: false);
  }

  ObsConnectionPreferencePlan _candidate(
    String stage,
    Map<String, Object?> shape, {
    required bool saving,
  }) {
    final Map<String, dynamic>? reply;
    try {
      reply = NativeObsAutomationPolicy.programRequest({
        'op': 'planObsConnectionPrefsV1',
        'stage': stage,
        ...shape,
      });
    } catch (_) {
      throw StateError('Rust OBS connection preferences policy unavailable');
    }
    if (reply == null ||
        reply['useDefaultHost'] is! bool ||
        reply['port'] is! int ||
        reply['enabled'] is! bool ||
        reply['autoReconnect'] is! bool ||
        !(saving
                ? const {'connect', 'disconnect'}
                : const {'connect', 'ignore'})
            .contains(reply['effect']) ||
        (saving &&
            !const {'write', 'delete'}.contains(reply['passwordIntent']))) {
      throw StateError('Rust OBS connection preferences policy unavailable');
    }
    return (
      useDefaultHost: reply['useDefaultHost'] as bool,
      port: reply['port'] as int,
      enabled: reply['enabled'] as bool,
      autoReconnect: reply['autoReconnect'] as bool,
      effect: reply['effect'] as String,
      passwordIntent: saving ? reply['passwordIntent'] as String : null,
    );
  }
}
