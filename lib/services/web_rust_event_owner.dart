import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import '../models/active_event_keys.dart';
import '../models/eew_event_group.dart';
import '../models/station_history_frame.dart';
import '../models/unified_quake_data.dart';
import '../models/quake_message.dart';
import 'rust_unified_event_wire.dart';
import 'sources/web_zj_typhoon_validation_port.dart';
import '../models/web_rust_active_views.dart';
import '../models/web_station_recorder_intent.dart';

@JS('Worker')
extension type _Worker._(JSObject _) implements JSObject {
  external factory _Worker(JSString url, JSObject options);
  external set onmessage(JSFunction handler);
  external set onerror(JSFunction handler);
  external void postMessage(JSAny? message);
  external void terminate();
}

extension type _WorkerEvent._(JSObject _) implements JSObject {
  external JSAny? get data;
  external String? get message;
}

/// Browser transport for one Rust owner. There is no business state, fallback,
/// extrapolation, or timer in this adapter. Replies are copied into Dart DTOs.
final class WebRustEventOwner {
  WebRustEventOwner({
    required this.onBatch,
    required this.onError,
    this.onUnifiedBatch,
    this.onRecorderStopped,
    this.onWolfxSocket,
    this.onWolfxDetail,
  }) : _worker = _Worker(
         Uri.base.resolve('rq_runtime_worker.mjs').toString().toJS,
         {'type': 'module', 'name': 'RhythmQuake Rust events'}.jsify()!
             as JSObject,
       ) {
    _worker.onmessage = _receive.toJS;
    _worker.onerror = ((_WorkerEvent event) {
      final error = StateError(event.message ?? 'Rust browser worker failed');
      dispose(error);
      onError(error);
    }).toJS;
  }

  final _Worker _worker;
  final void Function(Map<String, Object?>) onBatch;
  final void Function(Object) onError;
  final void Function(Map<String, dynamic>, Map<int, UnifiedQuakeData>)?
  onUnifiedBatch;
  final void Function(WebStationRecorderIntent)? onRecorderStopped;
  final void Function(List<Map<String, Object?>>)? onWolfxSocket;
  final void Function(List<Map<String, Object?>>)? onWolfxDetail;
  final _unifiedPool = <int, UnifiedQuakeData>{};
  final _pendingUnified = <int>{};
  int _unifiedSerial = 0;
  int _stationArchiveRequest = 0;
  bool _unifiedReady = false;
  final _productEpochs = <int, int>{};
  final _callerProductStates = <int, List<UnifiedQuakeData>?>{};
  int _productRequest = 0;
  int _productRevision = 0;
  int _bucketRequest = 0;
  int _catalogSerial = 0;
  final _catalogTokens = Expando<int>();
  int _catalogRevision = 0;
  int _catalogAppliedRevision = 0;
  List<QuakeMessage> _catalogFlatRows = const [];
  final _pending = <int, Completer<Map<String, Object?>>>{};
  final _activeViews = WebRustActiveViews();
  Map<int, WebRustActiveView> get activeViews => _activeViews.rows;
  int? get generation => _activeViews.generation;
  int get activeViewRevision => _activeViews.revision;

  /// Presentation binding shared with the native provider; only the current
  /// Rust session's acknowledged active rows take part.
  ActiveEventKeys<T> bindActiveKeys<T extends Object>(Map<int, T> pool) =>
      _activeViews.bindActiveKeys(pool);
  final _lifecycleRequests = <int, String>{};
  final _startupRequests = <int, int>{};
  int _lifecycleEpoch = 0;
  int _serial = 0;
  bool _disposed = false;

  WebZjTyphoonValidationPort get zjTyphoonValidation =>
      WebZjTyphoonValidationPort(
        request,
        () => _disposed ? -1 : _lifecycleEpoch,
      );

  void _receive(_WorkerEvent event) {
    if (_disposed) return;
    Completer<Map<String, Object?>>? reply;
    try {
      final data = (event.data.dartify() as Map).cast<String, Object?>();
      final result = (data['result'] as Map).cast<String, Object?>();
      final id = data['id'] as int?;
      reply = id == null ? null : _pending.remove(id);
      final lifecycle = id == null ? null : _lifecycleRequests.remove(id);
      final startupEpoch = id == null ? null : _startupRequests.remove(id);
      if (startupEpoch != null && startupEpoch != _lifecycleEpoch) {
        reply?.completeError(
          StateError('Rust history restore superseded by lifecycle change'),
        );
        return;
      }
      if (result['error'] case final String message) {
        final error = StateError(message);
        if (reply != null) {
          reply.completeError(error);
        } else {
          onError(error);
        }
        return;
      }
      if (result['wolfxSocket'] case final List actions
          when actions.isNotEmpty) {
        onWolfxSocket?.call([
          for (final action in actions)
            Map<String, Object?>.from(action as Map),
        ]);
      }
      if (result['wolfxDetail'] case final List actions
          when actions.isNotEmpty) {
        final transport = <Map<String, Object?>>[];
        for (final action in actions) {
          final row = Map<String, Object?>.from(action as Map);
          if (row['op'] == 'match') {
            _wolfxMapReplies
                .remove(row['id'])
                ?.complete(row['warnArea'] as String?);
          } else {
            transport.add(row);
          }
        }
        if (transport.isNotEmpty) onWolfxDetail?.call(transport);
      }
      if (result['rawInput'] case final Map raw) {
        final token = raw[r'$token'] as int;
        if (!_pendingUnified.contains(token)) {
          throw StateError('Unexpected raw Wolfx event DTO');
        }
        final dto = Map<String, dynamic>.from(raw);
        for (final field in ['magnitude', 'depth', 'lat', 'lng']) {
          if (dto[field] case final Map tagged) {
            dto[field] = switch (tagged[r'$rqF64']) {
              '7ff0000000000000' => double.infinity,
              'fff0000000000000' => double.negativeInfinity,
              _ => double.nan,
            };
          }
        }
        _unifiedPool[token] = UnifiedQuakeData.fromMap(dto);
      }
      if (lifecycle == 'start') _activeViews.start(result);
      if (lifecycle == 'stop') {
        _activeViews.stop(result);
        if (result['recorderIntent'] case final Map intent) {
          onRecorderStopped?.call(
            WebStationRecorderIntent.decode(intent, const {}),
          );
        }
        _unifiedReady = false;
        _productRevision = 0;
        _catalogRevision = 0;
        _catalogAppliedRevision = 0;
        _catalogFlatRows = const [];
        _unifiedPool.clear();
        _pendingUnified.clear();
      }
      if (result['batches'] case final List batches) {
        final detailInputs = result['rawInputs'] as List?;
        if (detailInputs != null && detailInputs.length != batches.length) {
          throw StateError('Wolfx detail DTO/batch count mismatch');
        }
        for (var index = 0; index < batches.length; index++) {
          if (detailInputs != null) {
            final raw = Map<String, dynamic>.from(detailInputs[index] as Map);
            final token = raw[r'$token'] as int;
            if (token <= 1 << 42 || _unifiedPool.containsKey(token)) {
              throw StateError('Unexpected Wolfx detail event token');
            }
            _unifiedPool[token] = UnifiedQuakeData.fromMap(raw);
          }
          final value = (batches[index] as Map).cast<String, Object?>();
          if (value['productSlotAck'] case final Map ack) {
            final epoch = _productEpochs[ack['requestId']];
            if (epoch != null && epoch != _lifecycleEpoch) continue;
          }
          final ack = value['productSlotAck'];
          final productRequest = ack is Map ? ack['requestId'] : null;
          final callerConsumes = _callerProductStates.containsKey(
            productRequest,
          );
          _activeViews.apply(value);
          if ((onUnifiedBatch, value['views']) case (
            final sink?,
            final List views,
          )) {
            for (final row in views.cast<Map>()) {
              _unifiedPool[row['id'] as int] = decodeUnifiedEventView(
                row,
                _unifiedPool,
              );
            }
            if (callerConsumes) {
              final display = value['jmaLpgmDisplay'] as Map;
              _callerProductStates[productRequest as int] = List.unmodifiable([
                for (final id in display['active'] as List) _unifiedPool[id]!,
              ]);
            } else {
              sink(value, Map.unmodifiable(_unifiedPool));
            }
            final retained = (value['retained'] as List).cast<int>().toSet();
            _unifiedPool.removeWhere(
              (id, _) =>
                  !retained.contains(id) && !_pendingUnified.contains(id),
            );
          }
          if (!callerConsumes) onBatch(value);
        }
      }
      reply?.complete(result);
    } catch (error, stack) {
      if (reply != null && !reply.isCompleted) {
        reply.completeError(error, stack);
      }
      dispose(error);
      onError(error);
    }
  }

  Future<Map<String, Object?>> request(Map<String, Object?> request) {
    if (_disposed) {
      return Future.error(StateError('Rust Web event owner is closed'));
    }
    final id = ++_serial;
    final kind = request['kind'];
    if (kind == 'start' || kind == 'stop') {
      ++_lifecycleEpoch;
      _lifecycleRequests[id] = kind as String;
    }
    final command = request['command'];
    if (kind == 'command' &&
        command is Map &&
        command['op'] == 'startupHistory') {
      _startupRequests[id] = _lifecycleEpoch;
    }
    final reply = Completer<Map<String, Object?>>();
    _pending[id] = reply;
    try {
      _worker.postMessage({'id': id, 'request': request}.jsify());
    } catch (error, stack) {
      _pending.remove(id);
      _lifecycleRequests.remove(id);
      _startupRequests.remove(id);
      reply.completeError(error, stack);
    }
    return reply.future;
  }

  /// Uses the same flat-catalog projection command as the native provider.
  /// Rust owns selection and order, including deduplication across buckets.
  Future<List<QuakeMessage>> projectCatalog(
    Map<String, List<QuakeMessage>> buckets, {
    required Set<String> sourceFilter,
    required double magnitudeFilter,
    required Map<String, double> bucketFilters,
    int? clockUs,
  }) async {
    if (!_unifiedReady) throw StateError('Rust catalog owner is not ready');
    final epoch = _lifecycleEpoch;
    final revision = ++_catalogRevision;
    final pool = <int, QuakeMessage>{};
    final names = <Object>[];
    for (final entry in buckets.entries) {
      final tokens = <int>[];
      for (final row in entry.value) {
        final token = _catalogTokens[row] ??= ++_catalogSerial;
        pool[token] = row;
        tokens.add(token);
      }
      names.add([entry.key, tokens]);
    }
    final result = await request({
      'kind': 'command',
      'clockUs': ?clockUs,
      'command': {
        'op': 'catalog',
        'catalogRevision': revision,
        'rows': [
          for (final entry in pool.entries)
            encodeCatalogEvent(entry.value, entry.key),
        ],
        'buckets': names,
        'sourceFilter': sourceFilter.toList(growable: false),
        'magnitudeFilter': magnitudeFilter,
        'bucketFilters': bucketFilters,
      },
    });
    if (_disposed || epoch != _lifecycleEpoch) {
      throw StateError(
        'Rust catalog projection superseded by a lifecycle change',
      );
    }
    final batch = (result['batches'] as List).whereType<Map>().singleWhere(
      (row) => row['catalogRevision'] == revision,
    );
    if (revision <= _catalogAppliedRevision) return _catalogFlatRows;
    final action = (batch['actions'] as List)
        .whereType<List>()
        .where((row) => row.length == 2 && row[0] == 'flat')
        .firstOrNull;
    if (action != null) {
      _catalogFlatRows = List.unmodifiable([
        for (final token in (action[1] as List).cast<int>()) pool[token]!,
      ]);
    }
    _catalogAppliedRevision = revision;
    return _catalogFlatRows;
  }

  /// Same command/ACK and original-object index projection as the native
  /// catalog owner. No local dedupe, sort, or failure fallback.
  Future<({List<QuakeMessage> rows, int notifications})> upsertBucketAsync(
    String bucket,
    List<QuakeMessage> current,
    QuakeMessage incoming,
    bool replayOnly, {
    int? clockUs,
  }) async {
    if (!_unifiedReady) throw StateError('Rust catalog owner is not ready');
    final epoch = _lifecycleEpoch;
    final serial = ++_bucketRequest;
    final input = List<QuakeMessage>.unmodifiable(current);
    Map<String, dynamic> describe(QuakeMessage row) =>
        encodeCatalogEvent(row, _catalogTokens[row] ??= ++_catalogSerial);
    final reply = await request({
      'kind': 'command',
      'clockUs': ?clockUs,
      'command': {
        'op': 'bucketUpsertAsync',
        'request': serial,
        'bucket': bucket,
        'rows': input.map(describe).toList(growable: false),
        'incoming': describe(incoming),
        'replayOnly': replayOnly,
      },
    });
    if (_disposed || epoch != _lifecycleEpoch) {
      throw StateError('Rust catalog reply superseded by a lifecycle change');
    }
    final ack =
        (reply['batches'] as List)
                .whereType<Map>()
                .expand(
                  (batch) =>
                      (batch['actions'] as List? ?? []).whereType<List>(),
                )
                .where(
                  (row) =>
                      row.length == 3 &&
                      row[0] == 'bucketUpsert' &&
                      row[1] == serial,
                )
                .single[2]
            as Map;
    return (
      rows: List<QuakeMessage>.unmodifiable([
        for (final index in (ack['indices'] as List).cast<int>())
          index == -1 ? incoming : input[index],
      ]),
      notifications: ack['notifications'] as int,
    );
  }

  /// Restores the same saved/history groups as the native Provider. Rust
  /// chooses report membership and order; host metadata and payloads stay
  /// attached to the original storage groups. No local merge or fallback.
  Future<List<EewEventGroup>> restoreStartupHistory(
    List<EewEventGroup> restored,
    List<EewEventGroup> live,
    Map<String, Object?> context, {
    int? clockUs,
  }) async {
    final epoch = _lifecycleEpoch;
    final input = [...restored, ...live];
    final tokens = <int, UnifiedQuakeData>{};
    Map<String, Object?> wire(UnifiedQuakeData report) {
      final id = ++_unifiedSerial;
      tokens[id] = report;
      _unifiedPool[id] = report;
      _pendingUnified.add(id);
      return encodeUnifiedEvent(report, id);
    }

    try {
      final reply = await request({
        'kind': 'command',
        'clockUs': ?clockUs,
        'command': {
          'op': 'startupHistory',
          'restoredCount': restored.length,
          'groups': [
            for (final group in input)
              [for (final report in group.reports) wire(report)],
          ],
          'eventIds': [for (final group in input) group.eventId],
          'firstArrivedUs': [
            for (final group in input)
              group.firstArrivedAt.microsecondsSinceEpoch,
          ],
          'context': context,
        },
      });
      if (_disposed || epoch != _lifecycleEpoch) {
        throw StateError('Rust history restore superseded by lifecycle change');
      }
      List<EewEventGroup>? output;
      for (final batch in (reply['batches'] as List).cast<Map>()) {
        for (final action in (batch['actions'] as List).cast<List>()) {
          switch (action[0]) {
            case 'startupHistory':
              output = [
                for (final row in (action[1] as List).cast<List>())
                  input[row[0] as int].copyWith(
                    reports: [for (final id in row[1] as List) tokens[id]!],
                  ),
              ];
            case 'historyOrder' when output != null:
              final before = output;
              output = [
                for (final index in action[1] as List) before[index as int],
              ];
          }
        }
      }
      if (output == null)
        throw StateError('Missing Rust history restore batch');
      return List.unmodifiable(output);
    } finally {
      for (final id in tokens.keys) {
        _pendingUnified.remove(id);
      }
    }
  }

  /// Queries the same persisted preference rows as the native provider.
  /// The host may save returned rows only for their acknowledged generation.
  Future<({int generation, Map<String, List<String>> rows})>
  exportPreferenceRows() async {
    final generation = this.generation;
    if (generation == null) throw StateError('Rust Web owner is not started');
    final epoch = _lifecycleEpoch;
    final response = await request({
      'kind': 'query',
      'command': {'op': 'export'},
    });
    if (_disposed ||
        epoch != _lifecycleEpoch ||
        generation != this.generation) {
      throw StateError(
        'Rust preference export superseded by a lifecycle change',
      );
    }
    final result = response['result'] as Map;
    final rows = (result['preferenceRows'] as Map).map<String, List<String>>(
      (key, value) =>
          MapEntry(key as String, List<String>.unmodifiable(value as List)),
    );
    return (
      generation: generation,
      rows: Map<String, List<String>>.unmodifiable(rows),
    );
  }

  /// Restore persisted rows on this same owner, before ready/admission drains.
  Future<void> importPreferenceRows(
    Map<String, List<String>> rows, {
    int? clockUs,
  }) async {
    await request({
      'kind': 'command',
      'clockUs': ?clockUs,
      'command': {'op': 'importRows', 'rows': rows},
    });
  }

  Future<void> readyUnified({int? clockUs}) async {
    if (onUnifiedBatch == null) throw StateError('No bound unified view sink');
    await request({
      'kind': 'command',
      'clockUs': ?clockUs,
      'command': {'op': 'ready'},
    });
    _unifiedReady = true;
  }

  /// Sends a typed USGS product replacement to Rust before publishing a view.
  /// The existing batch sink alone receives the authoritative active list.
  Future<({int revision, List<UnifiedQuakeData>? active})> _replaceProductSlot(
    String source,
    UnifiedQuakeData? event, {
    int? clockUs,
    bool callerConsumes = false,
  }) async {
    if (!_unifiedReady || onUnifiedBatch == null) {
      throw StateError('Bound unified view owner is not ready');
    }
    final epoch = _lifecycleEpoch;
    final requestId = ++_productRequest;
    _productEpochs[requestId] = epoch;
    if (callerConsumes) _callerProductStates[requestId] = null;
    final id = event == null ? null : ++_unifiedSerial;
    if (id != null) {
      _pendingUnified.add(id);
      _unifiedPool[id] = event!;
    }
    try {
      final reply = await request({
        'kind': 'command',
        'clockUs': ?clockUs,
        'command': {
          'op': 'replaceProductSlot',
          'requestId': requestId,
          'source': source,
          'event': id == null ? null : encodeUnifiedEvent(event!, id),
        },
      });
      if (_disposed || epoch != _lifecycleEpoch) {
        throw StateError(
          'Rust product replacement superseded by a lifecycle change',
        );
      }
      final replies = (reply['batches'] as List)
          .whereType<Map>()
          .map((row) => row['productSlotAck'])
          .whereType<Map>();
      final ack = replies.single;
      final revision = ack['revision'];
      if (ack['requestId'] != requestId ||
          ack['source'] != source ||
          revision is! int ||
          revision <= _productRevision) {
        throw StateError(
          'Rust rejected or superseded product replacement: $source',
        );
      }
      _productRevision = revision;
      return (revision: revision, active: _callerProductStates[requestId]);
    } finally {
      _callerProductStates.remove(requestId);
      _productEpochs.remove(requestId);
      if (id != null) _pendingUnified.remove(id);
    }
  }

  Future<int> replaceProductSlot(
    String source,
    UnifiedQuakeData? event, {
    int? clockUs,
  }) async =>
      (await _replaceProductSlot(source, event, clockUs: clockUs)).revision;

  /// Provider-facing variant. This result, not the regular batch callback,
  /// carries the authoritative product snapshot so the UI applies it once.
  Future<({int revision, List<UnifiedQuakeData> active})> submitProductSlot(
    String source,
    UnifiedQuakeData? event,
  ) async {
    final result = await _replaceProductSlot(
      source,
      event,
      callerConsumes: true,
    );
    return (
      revision: result.revision,
      active:
          result.active ?? (throw StateError('Rust product snapshot missing')),
    );
  }

  /// Seeds existing archive identities before this same session goes ready.
  Future<void> seedStationArchive(
    List<EewEventGroup> groups,
    String storagePrefix, {
    int? clockUs,
  }) async {
    final epoch = _lifecycleEpoch;
    await request({
      'kind': 'command',
      'clockUs': ?clockUs,
      'command': {
        'op': 'stationArchiveSeed',
        'storagePrefix': storagePrefix,
        'groups': [
          for (final group in groups)
            {
              'source': group.latest.source,
              'eventId': group.eventId,
              'storedKeys': group.storedStations?.frameKeys ?? const [],
              'frames': [
                for (final frame in group.stationFrames)
                  [frame.kind, frame.receivedAt.microsecondsSinceEpoch],
              ],
            },
        ],
      },
    });
    if (_disposed || epoch != _lifecycleEpoch) {
      throw StateError('Rust station archive seed belongs to a prior session');
    }
  }

  /// Saved stations remain with the host; only the clock and kind are sent
  /// to Rust. The ACK selects which histories can receive this exact payload.
  Future<List<({String source, String eventId})>> routeStationArchiveFrame(
    StationHistoryFrame frame, {
    required bool enabled,
    int? clockUs,
  }) async {
    if (!_unifiedReady) throw StateError('Rust station archive is not ready');
    final epoch = _lifecycleEpoch;
    final id = ++_stationArchiveRequest;
    final reply = await request({
      'kind': 'command',
      'clockUs': ?clockUs,
      'command': {
        'op': 'stationFrame',
        'requestId': id,
        'stationKind': frame.kind,
        'receivedAtUs': frame.receivedAt.microsecondsSinceEpoch,
        'enabled': enabled,
      },
    });
    if (_disposed || epoch != _lifecycleEpoch) {
      throw StateError('Rust station frame belongs to a prior session');
    }
    final replies = (reply['batches'] as List).cast<Map>().map(
      (batch) => batch['stationFrameAck'],
    );
    final ack = replies.whereType<Map>().singleWhere(
      (row) => row['requestId'] == id,
    );
    return List.unmodifiable([
      for (final row in (ack['targets'] as List).cast<List>())
        (source: row[0] as String, eventId: row[1] as String),
    ]);
  }

  Future<void> clearJmaLpgm(String eventId, {int? clockUs}) async {
    await request({
      'kind': 'command',
      'clockUs': ?clockUs,
      'command': {'op': 'clearJmaLpgm', 'eventId': eventId.trim()},
    });
  }

  /// Typed product input; Rust alone decides admission and inheritance.
  Future<String> wolfxDetailCommand(
    String op, {
    int? id,
    int? status,
    String? bodyBase64,
    int? nowUs,
    Map<String, Object?>? context,
  }) async {
    if (!_unifiedReady) throw StateError('Bound HTTP detail is not ready');
    final result = await request({
      'kind': 'command',
      'command': {
        'op': op,
        'id': ?id,
        'status': ?status,
        'bodyBase64': ?bodyBase64,
        'nowUs': ?nowUs,
        'context': ?context,
      },
    });
    return result['wolfxDetailAck'] as String;
  }

  int _wolfxMapSerial = 0;
  final _wolfxMapReplies = <int, Completer<String?>>{};

  Future<String?> wolfxDetailObservedMap(
    QuakeMessage summary,
    int nowUs,
  ) async {
    final id = ++_wolfxMapSerial;
    final reply = Completer<String?>();
    _wolfxMapReplies[id] = reply;
    try {
      await request({
        'kind': 'command',
        'command': {
          'op': 'wolfxDetailLookup',
          'id': id,
          'summary': encodeCatalogEvent(summary, 0),
          'nowUs': nowUs,
        },
      });
      return await reply.future;
    } finally {
      _wolfxMapReplies.remove(id);
    }
  }

  Future<Map<String, Object?>> wolfxDetailSnapshot(int nowUs) async {
    final reply = await request({
      'kind': 'query',
      'command': {'op': 'wolfxDetailSnapshot', 'nowUs': nowUs},
    });
    return Map<String, Object?>.from(reply['result'] as Map);
  }

  Future<void> wolfxSocketControl(String op, {int? generation}) async {
    if (!_unifiedReady) throw StateError('Bound source is not ready');
    await request({
      'kind': 'command',
      'command': {'op': op, 'generation': ?generation},
    });
  }

  Future<({String status, String? pong})> ingestWolfxCwaText(
    String? text,
    Map<String, Object?> context, {
    required bool enabled,
    int? clockUs,
    int? socketGeneration,
    Map<String, bool>? sourceEnabled,
  }) async {
    if (!_unifiedReady || onUnifiedBatch == null) {
      throw StateError('Bound raw source owner is not ready');
    }
    final id = ++_unifiedSerial;
    final epoch = _lifecycleEpoch;
    _pendingUnified.add(id);
    var retained = false;
    try {
      final result = await request({
        'kind': 'command',
        'clockUs': ?clockUs,
        'command': {
          'op': socketGeneration == null ? 'rawWolfxCwa' : 'wolfxSocketFrame',
          'generation': ?socketGeneration,
          'token': id,
          'text': ?text,
          'enabled': enabled,
          'sourceEnabled': ?sourceEnabled,
          'context': context,
        },
      });
      if (epoch != _lifecycleEpoch) throw StateError('Wolfx source stopped');
      final batches = result['batches'] as List;
      if (batches.isNotEmpty) {
        retained =
            ((batches.last as Map)['retained'] as List?)?.contains(id) ?? false;
      }
      final ack = result['rawWolfxCwaAck'] as Map;
      return (
        status: ack['status'] as String,
        pong: ack['reply'] == null ? null : jsonEncode(ack['reply']),
      );
    } finally {
      _pendingUnified.remove(id);
      if (!retained) _unifiedPool.remove(id);
    }
  }

  Future<void> admitUnified(
    UnifiedQuakeData event,
    Map<String, Object?> context, {
    int? clockUs,
    bool alreadyAccepted = false,
    bool suppressEffects = false,
    bool lpgmDirect = false,
  }) async {
    if (!_unifiedReady || onUnifiedBatch == null) {
      throw StateError('Bound unified view owner is not ready');
    }
    final id = ++_unifiedSerial;
    _pendingUnified.add(id);
    _unifiedPool[id] = event;
    final encoded = encodeUnifiedEvent(event, id);
    final bulletin = event.isJmaLpgm ? event.jmaLpgmBulletin : null;
    if (bulletin != null) {
      encoded[r'$webLpgmIngress'] = {
        'canceled': bulletin.isCanceled,
        'maxClass': bulletin.maxLgInt,
        'hasStations': bulletin.stations.isNotEmpty,
        'reportEpochUs': bulletin.reportTime?.microsecondsSinceEpoch,
      };
    }
    try {
      await request({
        'kind': 'command',
        'clockUs': ?clockUs,
        'command': {
          'op': bulletin == null ? 'admit' : 'webLpgmInput',
          if (bulletin != null) 'direct': lpgmDirect,
          'event': encoded,
          'context': context,
          'alreadyAccepted': alreadyAccepted,
          'suppressEffects': suppressEffects,
        },
      });
    } finally {
      _pendingUnified.remove(id);
    }
  }

  /// Sends the same admission command as the native provider.
  /// Completion acknowledges transport only: before ready, Rust may queue it.
  /// Views and action/effect intents are delivered exactly once via [onBatch].
  Future<void> admit(
    Map<String, Object?> event,
    Map<String, Object?> context, {
    int? clockUs,
  }) async {
    await request({
      'kind': 'command',
      'clockUs': ?clockUs,
      'command': {'op': 'admit', 'event': event, 'context': context},
    });
  }

  /// Read-only event comparisons on the same Rust owner that accepts reports.
  /// All four queries are posted together, ordered with admission requests.
  Future<({bool sameEew, bool sameRevision, bool sameInfo, bool sameBody})>
  compareEvents(
    Map<String, Object?> previous,
    Map<String, Object?> event,
  ) async {
    Future<bool> compare(String op) async {
      final reply = await request({
        'kind': 'query',
        'command': {'op': op, 'previous': previous, 'event': event},
      });
      final result = reply['result'];
      if (result is! bool) throw StateError('Invalid Rust identity reply: $op');
      return result;
    }

    final epoch = _lifecycleEpoch;
    final results = await Future.wait([
      compare('sameEew'),
      compare('sameRevision'),
      compare('sameInfo'),
      compare('sameBody'),
    ]);
    if (_disposed || epoch != _lifecycleEpoch) {
      throw StateError(
        'Rust event comparison superseded by a lifecycle change',
      );
    }
    return (
      sameEew: results[0],
      sameRevision: results[1],
      sameInfo: results[2],
      sameBody: results[3],
    );
  }

  void dispose([Object? error]) {
    if (_disposed) return;
    _disposed = true;
    _worker.terminate();
    for (final completer in _pending.values) {
      completer.completeError(error ?? StateError('Rust Web owner disposed'));
    }
    _pending.clear();
    for (final reply in _wolfxMapReplies.values) {
      reply.complete(null);
    }
    _wolfxMapReplies.clear();
    _lifecycleRequests.clear();
    _startupRequests.clear();
    _productEpochs.clear();
    _callerProductStates.clear();
    _unifiedPool.clear();
    _pendingUnified.clear();
    final generation = _activeViews.generation;
    if (generation != null) _activeViews.stop({'generation': generation});
  }
}
