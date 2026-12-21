import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../../models/volcano_event_data.dart';
import 'ashfall_native_unavailable.dart';
import 'native_station_core_library_io.dart';

abstract final class NativeJmaAshfall {
  static bool get supported =>
      Platform.isWindows && StationCoreLibrary.supported;
  static const selectedByBuild = bool.fromEnvironment(
    'RQ_JMA_ASHFALL_RUST_CANDIDATE',
  );

  static final _gate = StationCoreLibrary.library
      .lookupFunction<Int64 Function(Uint8, Int64), int Function(int, int)>(
        'rq_jma_ashfall_gate_v1',
      );
  static final _gap = StationCoreLibrary.library
      .lookupFunction<
        Int64 Function(Uint8, Int64, Int64),
        int Function(int, int, int)
      >('rq_jma_ashfall_gap_v1');
  static final _wire = StationCoreLibrary.library
      .lookupFunction<
        IntPtr Function(Uint8, Pointer<Uint8>, Size, Pointer<Uint8>, Size),
        int Function(int, Pointer<Uint8>, int, Pointer<Uint8>, int)
      >('rq_jma_ashfall_wire_v1');

  static void requireAbi() {
    try {
      _gate;
      _gap;
      _wire;
    } on ArgumentError catch (error) {
      throw AshfallNativeUnavailable(
        'Required native JMA ashfall supplement ABI unavailable: $error',
      );
    }
  }

  static int gate(int phase, int fact) => _gate(phase, fact);
  static int gap(DateTime? candidate, DateTime expected) => _gap(
    candidate == null ? 0 : 1,
    candidate?.microsecondsSinceEpoch ?? 0,
    expected.microsecondsSinceEpoch,
  );

  static Object? _decode(int phase, Map<String, dynamic> args) =>
      using((arena) {
        final bytes = JsonUtf8Encoder().convert(args);
        final input = arena<Uint8>(bytes.length + 1);
        input.asTypedList(bytes.length).setAll(0, bytes);
        final size = _wire(phase, input, bytes.length, nullptr, 0);
        if (size < 2) throw StateError('Native JMA ashfall rejected input');
        final output = arena<Uint8>(size);
        if (_wire(phase, input, bytes.length, output, size) != size) {
          throw StateError('Native JMA ashfall output changed size');
        }
        return jsonDecode(utf8.decode(output.asTypedList(size)));
      });

  static DateTime? time(Object? data) {
    if (data is! Map || data['civil'] is! List) return null;
    final c = (data['civil'] as List).cast<int>();
    final instant = data['isUtc'] == true ? DateTime.utc : DateTime.new;
    return instant(
      c[0],
      c[1],
      c[2],
      c[3],
      c[4],
      c[5],
      c[6] ~/ 1000,
      c[6] % 1000,
    );
  }

  static List<(String, Uri?, DateTime?)> feed(String xml, String kindCode) {
    final raw = _decode(1, {'xml': xml, 'kindCode': kindCode}) as List;
    return [
      for (final row in raw.cast<Map<String, dynamic>>())
        (
          row['id'] as String,
          Uri.tryParse(row['link'] as String),
          time(row['updated']),
        ),
    ];
  }

  static List<VolcanoAshfallWindow> detail(
    String xml, {
    String? expectedEvent,
  }) {
    final detail = _decode(0, {
      'xml': xml,
      'expectedEvent': expectedEvent,
    }) as Map<String, dynamic>?;
    if (detail == null) return const [];
    List<VolcanoAshfallItem> items(List<dynamic> raw) => List.unmodifiable([
      for (final i in raw.cast<Map<String, dynamic>>())
        VolcanoAshfallItem(
          phenomenon: i['phenomenon'] as String,
          phenomenonCode: i['phenomenonCode'] as String,
          areaNames: List.unmodifiable((i['areaNames'] as List).cast<String>()),
          areaCodes: List.unmodifiable((i['areaCodes'] as List).cast<String>()),
          plumeDirection: i['plumeDirection'] as String,
          distanceKm: (i['distanceKm'] as num?)?.toDouble(),
          sizeCm: (i['sizeCm'] as num?)?.toDouble(),
          polygons: List.unmodifiable([
            for (final polygon in (i['polygons'] as List).cast<List>())
              List<VolcanoAshfallCoordinate>.unmodifiable([
                for (final point in polygon.cast<Map<String, dynamic>>())
                  VolcanoAshfallCoordinate.fromMap(point),
              ]),
          ]),
        ),
    ]);
    return List.unmodifiable([
      for (final raw
          in (detail['windows'] as List).cast<Map<String, dynamic>>())
        VolcanoAshfallWindow(
          label: raw['label'] as String,
          startTime: time(raw['start']),
          endTime: time(raw['end']),
          items: items(raw['items'] as List),
        ),
    ]);
  }
}
