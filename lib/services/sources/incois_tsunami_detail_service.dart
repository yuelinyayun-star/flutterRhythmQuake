import 'dart:convert';

import 'package:http/http.dart' as http;

import '../native_jma_tsunami.dart';
import 'source_http_client.dart';
import 'tsunami_official_http_policy.dart';

/// Only follows the public JSON URL supplied by an INCOIS bulletin.
class IncoisTsunamiDetailService {
  IncoisTsunamiDetailService({http.Client? client}) : _client = client;
  final http.Client? _client;

  static bool _legacyAllows(Uri uri) =>
      uri.host == 'tsunami.incois.gov.in' &&
      uri.path.startsWith('/itews/DSSProducts/OPR/') &&
      uri.pathSegments.contains('NTWC') &&
      uri.path.endsWith('.json');

  Future<Map<String, dynamic>?> fetch(String rawUrl) =>
      fetchWithTimeout(rawUrl, const Duration(seconds: 10));

  Future<Map<String, dynamic>?> fetchWithTimeout(
    String rawUrl,
    Duration timeout, {
    bool Function(Uri)? authorize,
  }) async {
    if (!NativeJmaTsunami.supported) return null;
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) return null;
    final allowed = authorize?.call(uri) ??
        (TsunamiOfficialHttpPolicy.selected
            ? TsunamiOfficialHttpPolicy.allows('incoisDetail', uri)
            : _legacyAllows(uri));
    if (!allowed || (authorize != null && TsunamiOfficialHttpPolicy.selected &&
        !TsunamiOfficialHttpPolicy.available)) return null;
    final client = _client ?? createSourceHttpClient();
    try {
      final response = await client
          .get(uri.replace(scheme: 'https', port: 443))
          .timeout(timeout);
      if (!TsunamiOfficialHttpPolicy.statusAccepted(response.statusCode)) return null;
      return await NativeJmaTsunami.prepareAsync({
        'op': 'incoisDetail',
        'json': utf8.decode(response.bodyBytes),
      });
    } catch (_) {
      return null;
    } finally {
      if (_client == null) client.close();
    }
  }
}
