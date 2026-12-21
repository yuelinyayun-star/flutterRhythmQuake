abstract final class NativeUsgsCmtTensor {
  static const supported = false;
  static const selectedByBuild = false;
  static const lifecycleSelectedByBuild = false;
  static void requireLifecycleAbi() =>
      throw UnsupportedError('Rust USGS CMT lifecycle policy unavailable');
  static int lifecycle(int phase, int a, [int b = 0]) =>
      throw UnsupportedError('Rust USGS CMT lifecycle policy unavailable');
  static void requireAbi() =>
      throw UnsupportedError('Rust USGS CMT tensor policy unavailable');
  static (int, String)? choose(List<Object?> tensors) =>
      throw UnsupportedError('Rust USGS CMT tensor policy unavailable');
}
