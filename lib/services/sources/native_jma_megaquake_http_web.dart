import 'web_jma_public_bulletin_runtime.dart';

abstract final class NativeJmaMegaquakeHttp {
  static const _key = '__rqJmaMegaquakeWasm';
  static const supported = true;
  static const selected = bool.fromEnvironment(
    'RQ_JMA_MEGAQUAKE_HTTP_RUST_CANDIDATE',
    defaultValue: true,
  );
  static void requireAbi() => WebJmaPublicBulletinRuntime.requireAbi(_key);
  static Object? command(String op, Map<String, Object?> args) =>
      WebJmaPublicBulletinRuntime.command(_key, op, args);
}
