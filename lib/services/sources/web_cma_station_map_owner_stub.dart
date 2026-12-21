import 'package:http/http.dart' as http;

const selected = false;

final class WebCmaStationMapOwner {
  WebCmaStationMapOwner({
    required Future<http.Response> Function(Uri, bool, int, http.Client?) get,
    required void Function(List<dynamic>, List<String>) directory,
    required void Function(Map<String, dynamic>) observations,
  }) {
    throw UnsupportedError('Rust/Wasm CMA station map unavailable');
  }
  Future<void> ensure({
    required bool force,
    required bool has,
    DateTime? fetched,
    http.Client? client,
  }) async {}
  void preload(Iterable<String> ids, Map<String, int> observed) {}
}
