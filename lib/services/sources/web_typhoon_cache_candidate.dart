import 'dart:convert';

import 'web_typhoon_poll_candidate.dart';

/// Existing Web preference payload only. A host supplies the store; this class
/// never opens storage or contacts a network on its own.
final class WebTyphoonCacheCandidate<T> {
  WebTyphoonCacheCandidate({
    required this.readString,
    required this.writeString,
    required this.removeKey,
    required this.decodeDetail,
    this.decodeJson = jsonDecode,
  });

  static const key = 'typhoon_zj_active_cache_v1';
  final Future<String?> Function(String key) readString;
  final Future<bool> Function(String key, String value) writeString;
  final Future<bool> Function(String key) removeKey;
  final Future<CandidateTyphoonRow<T>> Function(Object? raw, String id)
  decodeDetail;
  final Object? Function(String value) decodeJson;

  Future<TyphoonDeferredCache<T>?> readEnvelope() async {
    final body = await readString(key);
    if (body == null) return null;
    final parsed = decodeJson(body);
    if (parsed is! Map || parsed['savedAt'] is! int) {
      throw const FormatException('Invalid typhoon cache envelope');
    }
    final savedAt = DateTime.fromMillisecondsSinceEpoch(
      parsed['savedAt'] as int,
    );
    return (
      savedUs: savedAt.microsecondsSinceEpoch,
      decodeRows: () async {
        final details = parsed['details'];
        if (details is! List)
          throw const FormatException('Invalid typhoon cache details');
        final rows = <CandidateTyphoonRow<T>>[];
        for (final raw in details) {
          if (raw is! Map)
            throw const FormatException('Invalid typhoon cache detail');
          final row = await decodeDetail(raw, raw['tfid'].toString());
          if (row.active) rows.add(row);
        }
        return rows;
      },
    );
  }

  Future<void> save(int savedUs, List<Object?> details) async {
    final savedAt = DateTime.fromMicrosecondsSinceEpoch(savedUs);
    // SharedPreferences booleans were best-effort and ignored by the old host.
    await writeString(
      key,
      jsonEncode({
        'savedAt': savedAt.millisecondsSinceEpoch,
        'details': details,
      }),
    );
  }

  Future<void> remove() async {
    await removeKey(key);
  }
}
