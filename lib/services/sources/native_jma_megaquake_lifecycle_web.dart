import 'web_jma_public_bulletin_runtime.dart';

abstract final class NativeJmaMegaquakeLifecycle {
  static const _key = '__rqJmaMegaquakeWasm';
  static const supported = true;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_JMA_MEGAQUAKE_LIFECYCLE_RUST_CANDIDATE',
    defaultValue: true,
  );
  static void requireAbi() => WebJmaPublicBulletinRuntime.requireAbi(_key);
  static int rule(int phase, int a, [int b = 0, int c = 0]) =>
      WebJmaPublicBulletinRuntime.rule(_key, phase, a, b, c);
}
