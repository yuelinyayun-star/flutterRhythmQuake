import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'connection_retry_store.dart';
import 'native_whews_connection.dart';
export 'connection_retry_store.dart' show MemoryConnectionRetryStore;

/// A station whitelist rejection is scoped to that endpoint, not all WHEWS feeds.
class WhewsAuthorizationPolicy {
  WhewsAuthorizationPolicy({ConnectionRetryStore? store})
    : _store =
          store ??
          storeOverride ??
          createConnectionRetryStore('whews_auth_block');
  @visibleForTesting
  static ConnectionRetryStore? storeOverride;
  final ConnectionRetryStore _store;
  static bool isTerminal(int? code) =>
      const {401, 403, 404, 429, 4401, 4403, 4008, 1008}.contains(code);
  static String endpoint(String url) {
    final uri = Uri.parse(url);
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
    ).toString();
  }

  String _key(String token) =>
      sha256.convert(utf8.encode(token.trim())).toString();
  static const nativeLoopbackRecordExperiment = bool.fromEnvironment(
    'RQ_NATIVE_WHEWS_LOOPBACK_REJECTION_RECORD',
  );

  @visibleForTesting
  bool nativeLoopbackRecord(String url) {
    final uri = Uri.tryParse(url);
    final eligible =
        nativeLoopbackRecordExperiment &&
        uri != null &&
        uri.scheme == 'ws' &&
        uri.host == '127.0.0.1' &&
        uri.hasPort &&
        uri.path == '/ws/all' &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment;
    if (eligible) NativeWhewsConnection.requireFeature('rejectionRecord');
    return eligible;
  }

  Map _recordOperation(String event, String url, Map record, [int? code]) =>
      NativeWhewsConnection.prepare({
        'op': 'rejection_record',
        'event': event,
        'endpoint': endpoint(url),
        'record': record,
        'code': ?code,
      }) as Map;

  Future<int?> blockedCode(String url, String token) =>
      _store.update(_key(token), (record) {
        if (nativeLoopbackRecord(url)) {
          return _recordOperation('read', url, record)['code'] as int?;
        }
        final paths = record['paths'] as Map?;
        final state = paths?[endpoint(url)] as Map?;
        return state?['blocked'] == true ? state!['code'] as int : null;
      });
  Future<void> block(String url, String token, int code) =>
      _store.update(_key(token), (record) {
        if (nativeLoopbackRecord(url)) {
          final updated = Map<String, dynamic>.from(
            _recordOperation('block', url, record, code)['record'] as Map,
          );
          record
            ..clear()
            ..addAll(updated);
          return;
        }
        final paths = Map<String, dynamic>.from(record['paths'] as Map? ?? {});
        paths[endpoint(url)] = {'blocked': true, 'code': code};
        record['paths'] = paths;
      });

  /// Only explicit credential save/login calls this; reload/start never does.
  Future<void> resumeToken(String token) =>
      _store.update(_key(token), (record) {
        record.clear();
      });
}
