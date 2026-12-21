import 'dart:async';

import 'package:flutter_background_service_android/flutter_background_service_android.dart'
    show RqServiceEventTrace;

import 'map_drag_trace.dart';

/// Diagnostic only. The sequence lives on the plugin wire envelope, never in
/// its 'args'. A weak identity association follows the business map after decode.
abstract final class MapAuxTrace {
  static const enabled =
      MapDragTrace.enabled && bool.fromEnvironment('RQ_MAP_AUX_PHASE_TRACE');
  static const _idKey = '_rq17TraceId';
  static final _receipt = Expando<(int, String)>('rq17.service.event');
  static int _sequence = DateTime.now().microsecondsSinceEpoch;

  // Never put a free-text source field, station identifier, or other payload
  // content in Perfetto. All labels have a fixed, audited vocabulary.
  static const _methods = {
    'foregroundMapAuxData',
    'foregroundCmtList',
    'foregroundAuxData',
    'foregroundSourceStatus',
    'foregroundUnifiedEvent',
    'foregroundQuakeEvent',
    'foregroundSourceList',
    'foregroundCencIrData',
    'foregroundCencIrList',
    'foregroundWeatherAlarm',
    'foregroundTsunamiEvent',
    'foregroundBridgeReady',
    'foregroundBufferedEvent',
    'stationHistoryRecordingEnded',
  };
  static const _kinds = {
    'fdsnStations',
    'fdsnStatus',
    'fdsnMotion',
    'volcanoSites',
    'fanRadar',
    'fanSatellite',
    'jmaRadar',
    'jmaSatelliteCloud',
    'nsmcSatelliteCloud',
    'cmaPrecipitation',
    'cmaWeather',
    'jmaWeather',
    'typhoon',
    'chinaWeatherAlarm',
    'jmaLpgm',
    'jmaMegaquake',
    'cencCmt',
    'usgsCmt',
    'jmaCmt',
    'fnetCmt',
    'hinetAquaCmt',
  };

  static String _tag(Object? method, Object? args) {
    if (method is! String || !_methods.contains(method)) return 'other';
    if (method != 'foregroundMapAuxData' &&
        method != 'foregroundCmtList' &&
        method != 'foregroundAuxData') {
      return method;
    }
    final kind = args is Map
        ? args[method == 'foregroundCmtList' ? 'source' : 'kind']
        : null;
    return '$method.${kind is String && _kinds.contains(kind) ? kind : 'other'}';
  }

  /// Install on both engines before configuring/running their service. No
  /// serialization to estimate size: the actual incoming ByteData supplies it.
  static void install() {
    if (!enabled) return;
    RqServiceEventTrace.send = (wire, invoke) {
      final id = ++_sequence;
      wire[_idKey] = id;
      final tag = _tag(wire['method'], wire['args']);
      final active = MapDragTrace.begin('RQ/aux.send.$tag');
      try {
        MapDragTrace.markTransient('RQ/aux.id.send.$id');
        invoke();
      } finally {
        MapDragTrace.end(active);
      }
    };
    RqServiceEventTrace.beginDecode = () =>
        MapDragTrace.begin('RQ/aux.decodeJson');
    RqServiceEventTrace.endDecode = MapDragTrace.end;
    RqServiceEventTrace.decoded = noteDecoded;
  }

  /// Runs immediately after the real JSON codec returned. No payload walking,
  /// pretty-print, hashing, copying or private information in a trace label.
  static void noteDecoded(Object? value, int actualBytes) {
    if (!enabled || value is! Map) return;
    final id = value[_idKey];
    final args = value['args'];
    if (id is! int || id <= 0) return;
    final tag = _tag(value['method'], args);
    if (args is Map) _receipt[args] = (id, tag);
    MapDragTrace.markTransient('RQ/aux.rx.$tag.$id.b$actualBytes');
  }

  static bool tracks(Object payload) => enabled && _receipt[payload] != null;

  static void apply(Map<String, dynamic> payload, void Function() work) {
    final receipt = enabled ? _receipt[payload] : null;
    if (receipt == null) {
      work();
      return;
    }
    final active = MapDragTrace.begin('RQ/aux.apply.${receipt.$2}');
    try {
      MapDragTrace.markTransient('RQ/aux.id.apply.${receipt.$1}');
      work();
    } finally {
      MapDragTrace.end(active);
    }
  }

  /// Transform handler forwards synchronously; covers the listener's initial
  /// synchronous body only, not later futures, raster work, or physical present.
  static Stream<Map<String, dynamic>> listenerTiming(
    Stream<Map<String, dynamic>> stream,
  ) => !enabled
      ? stream
      : stream.transform(
          StreamTransformer<
            Map<String, dynamic>,
            Map<String, dynamic>
          >.fromHandlers(
            handleData: (data, sink) {
              if (tracks(data)) {
                apply(data, () => sink.add(data));
              } else {
                sink.add(data);
              }
            },
          ),
        );
}
