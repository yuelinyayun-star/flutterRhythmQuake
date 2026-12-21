import 'package:http/http.dart' as http;

final class WebZhejiangCloudOwner<T extends Object> {
  WebZhejiangCloudOwner({
    required Future<http.Response> Function(Uri) get,
    required T? Function(List<dynamic>) project,
    required void Function(T?) publish,
  }) {
    throw UnsupportedError('Rust/Wasm Zhejiang cloud owner unavailable');
  }
  void start(Duration interval, int attempts) {}
  Future<void> fetch(int attempts) async {}
  void stop({required bool clear}) {}
  void dispose() {}
}
