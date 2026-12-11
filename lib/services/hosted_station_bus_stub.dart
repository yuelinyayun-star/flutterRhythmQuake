import 'dart:typed_data';

class HostedStationBus {
  HostedStationBus.reader() {
    throw UnsupportedError('Android station FFI unavailable');
  }
  HostedStationBus.writer() {
    throw UnsupportedError('Android station FFI unavailable');
  }
  void publish(Uint8List bytes) =>
      throw UnsupportedError('Android station FFI unavailable');
  Uint8List? next() =>
      throw UnsupportedError('Android station FFI unavailable');
  bool get hasRecentReader =>
      throw UnsupportedError('Android station FFI unavailable');
  int get currentEpoch => 0;
  int get lastEpoch => 0;
  void close() {}
}
