import 'dart:typed_data';

class HostedListBus {
  HostedListBus.reader() {
    throw UnsupportedError('Android station FFI unavailable');
  }
  HostedListBus.writer() {
    throw UnsupportedError('Android station FFI unavailable');
  }
  void publish(Uint8List bytes) =>
      throw UnsupportedError('Android station FFI unavailable');
  Uint8List? next() =>
      throw UnsupportedError('Android station FFI unavailable');
  bool get hasRecentReader =>
      throw UnsupportedError('Android station FFI unavailable');
  static int get activeEpoch => 0;
  int get currentEpoch => 0;
  int get lastEpoch => 0;
  void reset() => throw UnsupportedError('Android source-list FFI unavailable');
  void close() {}
}
