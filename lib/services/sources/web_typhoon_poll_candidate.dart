import 'dart:async';

typedef WorkerPort = Future<Map<String, Object?>> Function(
  Map<String, Object?>,
);

/// Original host DTO and source string identity remain distinct: the former
/// can be normalized for display, the latter is needed for old completeness.
final class CandidateTyphoonRow<T> {
  const CandidateTyphoonRow(this.id, this.active, this.dto, this.raw);
  final String id;
  final bool active;
  final T dto;
  final Object? raw;
}

typedef TyphoonDeferredCache<T> = ({
  int savedUs,
  Future<List<CandidateTyphoonRow<T>>> Function() decodeRows,
});

final class _Snapshot<T> {
  const _Snapshot(this.rows, this.details, this.complete, {this.commit});
  final List<CandidateTyphoonRow<T>> rows;
  final List<Object?> details;
  final bool complete;
  final Map<String, Object?>? commit;
}

/// Web transport/decoder ports for the Rust polling owner.
/// All network, scheduling and persistence must be supplied by the host.
final class WebTyphoonPollCandidate<T> {
  WebTyphoonPollCandidate({
    required this.request,
    required this.fetchIds,
    required this.fetchPrimary,
    required this.fetchBackup,
    this.readCache,
    this.readCacheEnvelope,
    required this.saveCache,
    required this.removeCache,
    required this.publish,
    required this.signature,
    required this.nowUs,
    this.schedule = _scheduleTimer,
  });

  final WorkerPort request;
  final Future<List<String>> Function() fetchIds;
  final Future<CandidateTyphoonRow<T>> Function(
    String id, {
    required bool manual,
  })
  fetchPrimary;
  final Future<List<CandidateTyphoonRow<T>>> Function() fetchBackup;
  final Future<({int savedUs, List<CandidateTyphoonRow<T>> rows})?> Function()?
  readCache;
  final Future<TyphoonDeferredCache<T>?> Function()? readCacheEnvelope;
  final Future<void> Function(int savedUs, List<Object?> details) saveCache;
  final Future<void> Function() removeCache;
  final void Function(List<T> rows) publish;
  final String Function(T row) signature;
  final int Function() nowUs;
  List<CandidateTyphoonRow<T>> _previous = [];
  final void Function() Function(Duration, void Function()) schedule;
  static void Function() _scheduleTimer(
    Duration delay,
    void Function() callback,
  ) {
    final timer = Timer(delay, callback);
    return timer.cancel;
  }

  void Function()? _cancelTimer;
  int _generation = 0;
  bool _abandoned = false;
  String _lastSignature = "";

  Future<Map<String, Object?>> _ask(
    String op,
    Map<String, Object?> input,
  ) async {
    final reply = await request({
      'kind': 'query',
      'command': {'op': op, 'input': input},
    });
    if (reply['error'] case final Object error) throw StateError('$error');
    final result = reply['result'];
    if (result is! Map)
      throw StateError('Rust typhoon poll capability unavailable');
    return result.cast<String, Object?>();
  }

  Future<Map<String, Object?>> _poll(
    String step, {
    int? generation,
    Map<String, Object?> fields = const {},
  }) => _ask('candidateTyphoonPoll', {
    'step': step,
    'generation': generation ?? _generation,
    ...fields,
  });

  void _apply(List<CandidateTyphoonRow<T>> rows) {
    final nextSignature = rows.map((row) => signature(row.dto)).join("||");
    if (_lastSignature == nextSignature && _previous.length == rows.length)
      return;
    _lastSignature = nextSignature;
    _previous = List.unmodifiable(rows);
    publish(List<T>.unmodifiable(rows.map((row) => row.dto)));
  }

  Future<void> start({Duration interval = const Duration(minutes: 5)}) async {
    if (_abandoned) return;
    final action = await _poll(
      'start',
      fields: {'intervalUs': interval.inMicroseconds},
    );
    if (_abandoned) return;
    if (action['snapshotV'] != 1)
      throw StateError('Rust Web typhoon source-plan capability unavailable');
    final generation = _generation = action['generation'] as int;
    _cancelTimer?.call();
    TyphoonDeferredCache<T>? cached;
    final deferred = readCacheEnvelope;
    try {
      if (deferred != null) {
        cached = await deferred();
      } else if (await readCache?.call() case final row?) {
        cached = (savedUs: row.savedUs, decodeRows: () async => row.rows);
      }
    } catch (_) {}
    if (_abandoned) return;
    final fields = <String, Object?>{
      'revision': action['revision'],
      'ageUs': cached == null ? null : nowUs() - cached.savedUs,
    };
    final cache = await _poll(
      'cacheRead',
      generation: generation,
      fields: fields,
    );
    if (_generation != generation) return;
    if (cache['publish'] == true && cached != null) {
      List<CandidateTyphoonRow<T>>? rows;
      try {
        rows = await cached.decodeRows();
      } catch (_) {}
      // The old static parse checked generation+revision again after decoding.
      if (rows != null && !_abandoned) {
        final commit = await _poll(
          'cacheRead',
          generation: generation,
          fields: fields,
        );
        if (_generation == generation && commit['publish'] == true) {
          _apply(rows.where((row) => row.active).toList());
        }
      }
    }
    if (_generation != generation) return;
    if (cache['refresh'] == true) await refresh(generation: generation);
  }

  Future<void> stop({bool clearState = false}) async {
    if (_abandoned) return;
    final action = await _poll('stop', fields: {'clearState': clearState});
    if (_abandoned) return;
    _generation = action['generation'] as int;
    _cancelTimer?.call();
    _cancelTimer = null;
    if (action['clearState'] == true) {
      _previous = [];
      _lastSignature = '';
    }
  }

  /// Retire the browser host synchronously before closing its Worker.
  void abandon() {
    _abandoned = true;
    _generation = -1;
    _cancelTimer?.call();
    _cancelTimer = null;
  }

  Future<void> refresh({int? generation}) async {
    if (_abandoned) return;
    final epoch = generation ?? _generation;
    final Map<String, Object?> begin;
    try {
      begin = await _poll('begin', generation: epoch);
    } catch (_) {
      if (_abandoned) return;
      rethrow;
    }
    if (begin['fetch'] != true || _generation != epoch) return;
    _cancelTimer?.call();
    var complete = false;
    try {
      final result = await _fetch(_previous, epoch: epoch);
      if (_abandoned) return;
      final action = result.commit;
      if (action == null || action['publish'] != true || _generation != epoch)
        return;
      complete = result.complete;
      _apply(result.rows);
      if (action['cache'] == 'none') return;
      final write = await _poll('cacheWrite', generation: epoch);
      if (write['allowed'] != true || _generation != epoch) return;
      try {
        if (action['cache'] == 'remove') {
          await removeCache();
        } else if (action['cache'] == 'save') {
          await saveCache(nowUs(), result.details);
        }
      } catch (_) {} // Matches old best-effort persistence.
    } catch (_) {
      // A transport failure is not an empty snapshot; retain prior publication.
    } finally {
      if (!_abandoned) await _finishRefresh(epoch, complete);
    }
  }

  Future<void> _finishRefresh(int epoch, bool complete) async {
    try {
      final done = await _poll(
        'finish',
        generation: epoch,
        fields: {'complete': complete},
      );
      final delay = done['scheduleAfterUs'];
      if (_generation == epoch && delay is int) {
        _cancelTimer = schedule(
          Duration(microseconds: delay),
          () => unawaited(refresh(generation: epoch)),
        );
      }
    } catch (_) {
      if (!_abandoned) rethrow;
    }
  }

  Future<List<T>> activeNow() async {
    final result = await _fetch([]);
    if (!result.complete)
      throw const FormatException('Incomplete typhoon data');
    return result.rows.map((r) => r.dto).toList();
  }

  Future<List<T>> byId(String tfid) async {
    final id = tfid.trim();
    return id.isEmpty ? [] : [(await fetchPrimary(id, manual: true)).dto];
  }

  Future<_Snapshot<T>> _fetch(
    List<CandidateTyphoonRow<T>> previous, {
    int? epoch,
  }) async {
    List<String>? ids;
    final primary = <CandidateTyphoonRow<T>?>[];
    try {
      ids = await fetchIds();
    } catch (_) {
      // Report primary transport failure to the same Worker arbiter.
    }
    if (_abandoned) throw StateError("Rust typhoon host detached");
    if (ids != null) {
      // Perform exactly the ordered I/O selected by Rust's activity parser.
      for (final id in ids) {
        if (_abandoned) throw StateError("Rust typhoon host detached");
        try {
          primary.add(await fetchPrimary(id, manual: false));
        } catch (_) {
          primary.add(null);
        }
      }
    }
    if (_abandoned) throw StateError("Rust typhoon host detached");
    final input = <String, Object?>{
      'ids': ids,
      'scopeGeneration': epoch,
      'previous': [
        for (final row in previous) [row.id, row.active],
      ],
      'detail': [
        for (final row in primary)
          if (row == null)
            null
          else
            [
              row.id,
              row.active,
              if (row.raw case final Map m)
                m['tfid'] is String ? m['tfid'] : null
              else
                null,
            ],
      ],
    };
    Future<Map<String, Object?>> decide() =>
        _poll('snapshot', generation: epoch, fields: input);
    var decision = await decide();
    List<CandidateTyphoonRow<T>> backup = const [];
    Object? backupError;
    StackTrace? backupStack;
    if (decision['do'] == 'backup') {
      try {
        backup = await fetchBackup();
        input['backup'] = [for (final row in backup) row.id];
      } catch (error, stack) {
        backupError = error;
        backupStack = stack;
        input['backup'] = null;
      }
      if (_abandoned) throw StateError("Rust typhoon host detached");
      decision = await decide();
    }
    if (decision['do'] == 'failure' && backupError != null)
      Error.throwWithStackTrace(backupError, backupStack!);
    if (decision['do'] != 'render')
      throw StateError('Unavailable Rust typhoon snapshot');
    CandidateTyphoonRow<T> resolve(dynamic item) {
      final pair = item as List<dynamic>, index = pair[1] as int;
      return switch (pair[0]) {
        'previous' => previous[index],
        'primary' => primary[index]!,
        'backup' => backup[index],
        _ => throw StateError('Unknown Rust typhoon render handle'),
      };
    }

    return _Snapshot<T>(
      [for (final item in (decision['rows'] as List)) resolve(item)],
      [
        for (final index in (decision['details'] as List))
          primary[index as int]!.raw,
      ],
      decision['complete'] == true,
      commit: (decision['commit'] as Map?)?.cast<String, Object?>(),
    );
  }
}

/// The only effects delegated by this adapter are transport and model decoding.
/// The formal Web entry uses the same interface. Injected senders enable tests
/// without any real network request.
final class WebTyphoonRouteCandidate<T> {
  const WebTyphoonRouteCandidate({
    required this.appBase,
    required this.nowMs,
    required this.send,
    required this.sendJianWithLimiter,
    required this.decode,
    required this.ids,
    required this.detail,
    required this.jianRows,
  });
  final Uri appBase;
  final int Function() nowMs;
  final Future<({int status, List<int> bytes})> Function(
    Uri,
    Map<String, String> headers,
  )
  send;
  final Future<({int status, List<int> bytes})> Function(Uri)
  sendJianWithLimiter;
  final Object? Function(List<int>) decode;
  final Future<List<String>> Function(Object?) ids;
  final Future<CandidateTyphoonRow<T>> Function(Object?, String) detail;
  final Future<List<CandidateTyphoonRow<T>>> Function(List<int>) jianRows;

  Uri primaryUri(String path) {
    final upstream = Uri.parse('https://typhoon.slt.zj.gov.cn/Api/$path')
        .replace(queryParameters: {'time': '${nowMs()}'});
    return appBase
        .resolve(
          '/api/zhejiang-weather/${upstream.path.substring('/Api/'.length)}',
        )
        .replace(query: upstream.query);
  }

  Future<List<int>> _primary(String path) async {
    final uri = primaryUri(path);
    final reply = await send(uri, const {
      'Accept': 'application/json',
    }).timeout(const Duration(seconds: 14));
    if (reply.status != 200) throw StateError('Typhoon HTTP ${reply.status}');
    return reply.bytes;
  }

  Future<List<String>> fetchIds() async =>
      ids(decode(await _primary('TyhoonActivity')));
  Future<CandidateTyphoonRow<T>> fetchPrimary(
    String id, {
    required bool manual,
  }) async {
    final encoded = manual ? Uri.encodeComponent(id) : id;
    return detail(decode(await _primary('TyphoonInfo/$encoded')), id);
  }

  Future<List<CandidateTyphoonRow<T>>> fetchBackup() async {
    final uri = Uri.https('api.sismotide.top', '/get/typhoon.php');
    // Preserve old default-client behavior: rate limiter before the HTTP timeout
    // is subject to the timer behavior of the transport supplied by the host.
    final reply = await sendJianWithLimiter(uri);
    if (reply.status != 200)
      throw StateError('Jian typhoon HTTP ${reply.status}');
    return jianRows(reply.bytes);
  }
}
