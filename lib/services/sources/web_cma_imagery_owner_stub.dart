import 'dart:typed_data';

import 'package:http/http.dart' as http;

final class WebCmaImageryOwner<T extends Object> {
  WebCmaImageryOwner({
    required bool rain,
    required DateTime Function() now,
    required Future<http.Response> Function(Uri) get,
    required Future<T> Function(int, Uint8List, int, int) decode,
    required void Function(T) publish,
    required void Function(T) discard,
    required void Function() clear,
    required void Function() cached,
  }) {
    throw UnsupportedError('Rust/Wasm realtime CMA imagery unavailable');
  }
  Future<void> start(Duration interval, int attempts) async {}
  Future<void> fetch(int attempts) async {}
  void stop({required bool clear}) {}
  void dispose() {}
}
