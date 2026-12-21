import 'native_background_api_policy.dart';

enum EditionSourceStart { globalQuake, jianIcl, chinaEewIcl }

/// Execute the same commands during real startup and isolated host tests.
void dispatchEditionSources({
  required bool hasGlobalQuake,
  required bool hasIcl,
  required bool Function(EditionSourceStart) isEnabled,
  required void Function(EditionSourceStart) connect,
}) {
  final commands = EditionSourceStart.values;
  if (!nativeBackgroundReloadSupported) {
    // Unsupported hosts retain the original policy.
    if (hasGlobalQuake && isEnabled(commands[0])) connect(commands[0]);
    if (hasIcl && isEnabled(commands[1])) connect(commands[1]);
    if (hasIcl && isEnabled(commands[2])) connect(commands[2]);
    return;
  }
  final edition = (hasGlobalQuake ? 1 : 0) | (hasIcl ? 2 : 0);
  // Re-read reachability in sequence: connect may call a synchronous host
  // observer before the next source is evaluated.
  var plan = nativeBackgroundEditionStartPlan(edition, 7);
  if ((plan & ~63) != 0) throw StateError('Invalid native source start plan');
  while (plan != 0) {
    final command = plan & 3;
    if (command == 0) throw StateError('Invalid native source start command');
    final source = commands[command - 1];
    final enabled = (isEnabled(source) ? 1 : 0) << source.index;
    switch (nativeBackgroundEditionStartPlan(edition, enabled)) {
      case 0:
        break;
      case final actual when actual == command:
        connect(source);
      default:
        throw StateError('Invalid native source eligibility result');
    }
    plan >>= 2;
  }
}

/// Act on current foreground settings, without reading them if the host owns
/// the connections. The host is checked per command because a connect callback
/// can hand off ownership before the next source is reached.
void dispatchForegroundEditionSources({
  required bool isWeb,
  required bool hasGlobalQuake,
  required bool hasIcl,
  required bool Function() isAndroidHosted,
  required bool? Function(EditionSourceStart) readEnabled,
  required void Function(EditionSourceStart) connect,
}) {
  if (isWeb) return;
  dispatchEditionSources(
    hasGlobalQuake: hasGlobalQuake,
    hasIcl: hasIcl,
    isEnabled: (source) => !isAndroidHosted() && readEnabled(source) == true,
    connect: connect,
  );
}
