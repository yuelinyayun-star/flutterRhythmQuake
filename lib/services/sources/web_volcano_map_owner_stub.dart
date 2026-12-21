import 'package:http/http.dart' as http;

import '../../models/jma_volcano_site.dart';

final class WebVolcanoMapOwner {
  WebVolcanoMapOwner({
    required Future<http.Response> Function(Uri, Map<String, String>, Duration)
    get,
    required List<JmaVolcanoSite> Function() retained,
    required void Function(List<JmaVolcanoSite>) publish,
  }) {
    throw UnsupportedError('Rust/Wasm JMA volcano map unavailable');
  }
  void start(Duration interval) {}
  void stop() {}
  Future<void> fetch() async {}
  void dispose() {}
}
