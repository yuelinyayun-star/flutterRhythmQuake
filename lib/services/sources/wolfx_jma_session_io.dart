import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../models/jma_lpgm_bulletin.dart';
import '../../models/unified_quake_data.dart';
import 'native_station_core_library_io.dart';
import 'wolfx_jma_session_portable.dart' as portable;

export 'wolfx_jma_session_portable.dart'
    show DetailSession, DetailRead, DetailResponse;

final _read = StationCoreLibrary.library
    .lookupFunction<
      Uint32 Function(Bool, Bool, Bool, Int64),
      int Function(bool, bool, bool, int)
    >('rq_wolfx_feed_read');
final _response = StationCoreLibrary.library
    .lookupFunction<Uint32 Function(Bool, Int32), int Function(bool, int)>(
      'rq_wolfx_feed_response',
    );

portable.DetailRead detailRead(
  bool manual,
  bool running,
  bool pending,
  int? ageUs,
) => StationCoreLibrary.supported
    ? portable.DetailRead.values[_read(
        manual,
        running,
        pending,
        ageUs ?? 0x7fffffffffffffff,
      )]
    : portable.detailRead(manual, running, pending, ageUs);

portable.DetailResponse detailResponse(bool current, int status) =>
    StationCoreLibrary.supported
    ? portable.DetailResponse.values[_response(current, status)]
    : portable.detailResponse(current, status);

portable.DetailSession openDetailSession() => StationCoreLibrary.supported
    ? _NativeSession()
    : portable.openDetailSession();

final class _NativeSession implements portable.DetailSession, Finalizable {
  static final _library = StationCoreLibrary.library;
  static final _open = _library
      .lookupFunction<
        Pointer<Void> Function(Pointer<Uint8>, Size),
        Pointer<Void> Function(Pointer<Uint8>, int)
      >('rq_wolfx_feed_open_v1');
  static final _release = _library.lookup<NativeFinalizerFunction>(
    'rq_wolfx_feed_close',
  );
  static final _close = _release.asFunction<void Function(Pointer<Void>)>();
  static final _finalizer = NativeFinalizer(_release);
  static final _prepare = _library
      .lookupFunction<
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          Size,
          Bool,
          Pointer<Size>,
        ),
        Pointer<Uint8> Function(
          Pointer<Void>,
          Pointer<Uint8>,
          int,
          bool,
          Pointer<Size>,
        )
      >('rq_wolfx_feed_prepare');
  static final _free = _library
      .lookupFunction<
        Void Function(Pointer<Uint8>, Size),
        void Function(Pointer<Uint8>, int)
      >('rq_wolfx_jma_detail_free');
  static final _order = _library
      .lookupFunction<
        IntPtr Function(Pointer<Void>, Pointer<Int64>, Size),
        int Function(Pointer<Void>, Pointer<Int64>, int)
      >('rq_wolfx_feed_order');
  static final _claim = _library
      .lookupFunction<
        Bool Function(Pointer<Void>, Size),
        bool Function(Pointer<Void>, int)
      >('rq_wolfx_feed_claim');
  static final _end = _library
      .lookupFunction<
        Void Function(Pointer<Void>, Bool, Bool),
        void Function(Pointer<Void>, bool, bool)
      >('rq_wolfx_feed_end');

  late Pointer<Void> _handle;
  List<UnifiedQuakeData> _observations = const [];
  String? _digest;
  bool _initialized = false;

  _NativeSession() {
    for (final name in const [
      'rq_wolfx_feed_open_v1',
      'rq_wolfx_feed_close',
      'rq_wolfx_feed_prepare',
      'rq_wolfx_feed_order',
      'rq_wolfx_feed_claim',
      'rq_wolfx_feed_end',
      'rq_wolfx_jma_detail_free',
      'rq_wolfx_feed_read',
      'rq_wolfx_feed_response',
    ]) {
      if (!_library.providesSymbol(name)) {
        throw StateError('Station-core is missing $name');
      }
    }
    _attach(_open(nullptr, 0));
  }

  void _attach(Pointer<Void> handle) {
    _handle = handle;
    if (_handle == nullptr) throw StateError('Cannot open Wolfx JMA feed');
    _finalizer.attach(this, _handle, detach: this);
  }

  @override
  void close() {
    if (_handle == nullptr) return;
    _finalizer.detach(this);
    _close(_handle);
    _handle = nullptr;
  }

  @override
  List<UnifiedQuakeData> snapshot() => _observations.toList(growable: false);

  Map<String, dynamic>? _decode(Uint8List bytes, bool live) => using((arena) {
    final input = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    final length = arena<Size>();
    input.asTypedList(bytes.length).setAll(0, bytes);
    final output = _prepare(_handle, input, bytes.length, live, length);
    if (output == nullptr) throw const FormatException('Wolfx JMA detail');
    try {
      return jsonDecode(utf8.decode(output.asTypedList(length.value)))
          as Map<String, dynamic>?;
    } finally {
      _free(output, length.value);
    }
  });

  static UnifiedQuakeData _event(Map<String, dynamic> map) {
    // Preserve the adapter's key order in persisted source payloads.
    final payload = map['sourcePayload'] as Map<String, dynamic>;
    map['sourcePayload'] = {
      'eventId': payload['eventId'],
      'report': payload['report'],
      'hypocenter': ?payload['hypocenter'],
    };
    final raw = map.remove('jmaLpgmBulletin') as Map<String, dynamic>?;
    final event = UnifiedQuakeData.fromMap(map);
    if (raw == null) return event;
    // Unlike the persistence decoder, the live adapter exposes read-only lists.
    final stations = (raw['stations'] as List).cast<Map>().map((item) {
      final station = JmaLpgmStation.fromMap(item);
      return JmaLpgmStation(
        name: station.name,
        code: station.code,
        intensity: station.intensity,
        lgInt: station.lgInt,
        sva: station.sva,
        lgIntPerPeriod: List.unmodifiable(station.lgIntPerPeriod),
        svaPerPeriod: List.unmodifiable(station.svaPerPeriod),
        prefecture: station.prefecture,
        area: station.area,
      );
    });
    return event.copyWith(
      jmaLpgmBulletin: JmaLpgmBulletin(
        eventId: event.eventId,
        serial: raw['serial'] as int,
        infoType: raw['infoType'] as String,
        headline: raw['headline'] as String,
        maxInt: raw['maxInt'] as String,
        maxLgInt: raw['maxLgInt'] as int,
        lgCategory: raw['lgCategory'] as String,
        originTime: event.originTime,
        reportTime: event.reportTime,
        publishedAt: DateTime.tryParse('${raw['publishedAt'] ?? ''}'),
        hypocenter: event.hypocenter,
        latitude: event.lat,
        longitude: event.lng,
        depthKm: (raw['depthKm'] as num?)?.toDouble(),
        magnitude: (raw['magnitude'] as num?)?.toDouble(),
        detailUrl: raw['detailUrl'] as String,
        regions: List.unmodifiable(
          (raw['regions'] as List).cast<Map>().map(JmaLpgmRegion.fromMap),
        ),
        stations: List.unmodifiable(stations),
      ),
    );
  }

  @override
  void receive(
    Uint8List bytes,
    DateTime Function() now,
    void Function(UnifiedQuakeData)? onReport,
    bool Function() current,
  ) {
    // dispose releases history but the original feed kept its HTTP snapshot.
    // Only a later response on that same instance needs to restore the keys.
    if (_handle == nullptr) {
      final state = utf8.encode(
        jsonEncode([
          _initialized,
          _digest,
          [
            for (final event in _observations)
              {
                'eventId': event.eventId,
                'report': {'id': event.sourcePayload!['report']['id']},
              },
          ],
        ]),
      );
      using((arena) {
        final input = arena<Uint8>(state.length);
        input.asTypedList(state.length).setAll(0, state);
        _attach(_open(input, state.length));
      });
    }
    final batch = _decode(bytes, onReport != null);
    if (batch == null) return;
    var delivered = false;
    try {
      final events = (batch['events'] as List)
          .cast<Map<String, dynamic>>()
          .map(_event)
          .toList(growable: false);
      final observations = (batch['observations'] as List)
          .cast<int>()
          .map((i) => i < 0 ? _observations[~i] : events[i])
          .toList(growable: false);
      final indices = using((arena) {
        final length = events.length * 2;
        final times = arena<Int64>(length == 0 ? 1 : length);
        for (var i = 0; i < events.length; i++) {
          final event = events[i];
          final bulletin = event.jmaLpgmBulletin;
          final stamp = bulletin?.freshnessTime ?? event.reportTime;
          times[i * 2] = stamp?.microsecondsSinceEpoch ?? -9223372036854775808;
          times[i * 2 + 1] = bulletin != null && stamp != null
              ? now().microsecondsSinceEpoch
              : 0;
        }
        final count = _order(_handle, times, length);
        if (count < 0 || count > events.length) {
          throw StateError('Invalid Wolfx publication order');
        }
        return times.asTypedList(count).toList(growable: false);
      });
      _observations = observations;
      for (final index in indices) {
        if (!current()) return;
        if (_claim(_handle, index)) onReport?.call(events[index]);
      }
      delivered = true;
    } finally {
      // The listener may stop or dispose synchronously, including on the last row.
      if (_handle != nullptr) {
        final commit = delivered && current();
        _end(_handle, delivered, commit);
        if (commit) {
          _digest = batch['digest'] as String?;
          _initialized = true;
        }
      }
    }
  }
}
