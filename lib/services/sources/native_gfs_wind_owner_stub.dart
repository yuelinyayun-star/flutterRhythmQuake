import 'package:http/http.dart' as http;

final class NativeGfsWindOwner {
  NativeGfsWindOwner(Future<http.Response> Function(bool, Uri) get) {
    throw UnsupportedError('Native Rust GFS request owner unavailable');
  }
  Future<({int time, List<dynamic> vectors})> fetch(
    double s,
    double n,
    double w,
    double e,
  ) async {
    throw UnsupportedError('Native Rust GFS request owner unavailable');
  }

  void clearCache() {}
}
