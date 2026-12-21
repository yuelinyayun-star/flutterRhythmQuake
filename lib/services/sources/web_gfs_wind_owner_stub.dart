import 'package:http/http.dart' as http;

final class WebGfsWindOwner {
  WebGfsWindOwner(Future<http.Response> Function(bool, Uri) get) {
    throw UnsupportedError('Rust/Wasm GFS HTTP owner unavailable');
  }
  Future<({int time, List<dynamic> vectors})> fetch(
    double s,
    double n,
    double w,
    double e,
  ) async {
    throw UnsupportedError('Rust/Wasm GFS HTTP owner unavailable');
  }

  void clearCache() {}
}
