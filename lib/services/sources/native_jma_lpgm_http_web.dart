import 'web_jma_public_bulletin_runtime.dart';

abstract final class NativeJmaLpgmHttp {
  static const _key = '__rqJmaLpgmWasm';
  static const supported = true;
  static const selected = bool.fromEnvironment(
    'RQ_JMA_LPGM_HTTP_RUST_CANDIDATE',
    defaultValue: true,
  );
  static void requireAbi() => WebJmaPublicBulletinRuntime.requireAbi(_key);
  static Object? command(String op, Map<String, Object?> args) =>
      WebJmaPublicBulletinRuntime.command(_key, op, args);
}
