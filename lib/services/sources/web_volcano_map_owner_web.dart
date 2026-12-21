import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../models/jma_volcano_site.dart';

@JS('__rqVolcanoWebOwnerWasm')
external _Bridge? get _installed;

extension type _Bridge(JSObject _) implements JSObject {
  external int open();
  external void close(int h);
  external String command(int h, JSUint8Array head, JSUint8Array body);
}

final class WebVolcanoMapOwner {
  WebVolcanoMapOwner({
    required this.get,
    required this.retained,
    required this.publish,
  }) : _bridge =
           _installed ??
           (throw UnsupportedError('Rust/Wasm JMA volcano map unavailable')) {
    _handle = _bridge.open();
    if (_handle == 0)
      throw StateError('Rust/Wasm JMA volcano map allocation failed');
    _finalizer.attach(this, (_bridge, _handle), detach: this);
  }
  static final _finalizer = Finalizer<(_Bridge, int)>((x) => x.$1.close(x.$2));
  final Future<http.Response> Function(Uri, Map<String, String>, Duration) get;
  final List<JmaVolcanoSite> Function() retained;
  final void Function(List<JmaVolcanoSite>) publish;
  final _Bridge _bridge;
  final _clock = Stopwatch()..start();
  final _calls = <int, Completer<void>>{};
  int _handle = 0, _serial = 0;
  Timer? _timer;

  void start(Duration interval) =>
      _command({'op': 'start', 'interval': interval.inMilliseconds});
  void stop() => _command({'op': 'stop'});
  Future<void> fetch() {
    final call = ++_serial;
    final result = Completer<void>();
    _calls[call] = result;
    try {
      _command({'op': 'fetch', 'call': call});
    } catch (e, s) {
      _calls.remove(call)?.completeError(e, s);
    }
    return result.future;
  }

  Future<void> _fetch(Map row) async {
    final p = row['plan'] as List;
    http.Response? result;
    try {
      result = await get(
        Uri.parse(p[0] as String),
        Map<String, String>.from(p[2] as Map),
        Duration(seconds: p[1] as int),
      );
    } catch (_) {}
    if (_handle != 0)
      _command({
        'op': 'reply',
        'token': row['token'],
        'product': row['product'],
        'status': result?.statusCode ?? 0,
      }, body: result?.bodyBytes);
  }

  static List<Object>? _wire(DateTime? time) =>
      time == null ? null : [time.microsecondsSinceEpoch, time.isUtc];
  static DateTime? _date(Object? wire) => wire is List
      ? DateTime.fromMicrosecondsSinceEpoch(
          wire[0] as int,
          isUtc: wire[1] as bool,
        )
      : null;
  Map<String, Object?> _warning(JmaVolcanoSite site) => {
    'code': site.code,
    'alertLevel': site.alertLevel,
    'warningKindCode': site.warningKindCode,
    'warningKindName': site.warningKindName,
    'warningAlarm': site.warningAlarm,
    'warningReportTime': _wire(site.warningReportTime),
  };
  void _dates(Map row) {
    final parsed = <String, List<Object>?>{
      for (final s in (row['dates'] as List).cast<String>())
        s: _wire(DateTime.tryParse(s)),
    };
    _command({
      'op': 'clock',
      'token': row['token'],
      'dates': parsed,
      if (row['retained'] == true)
        'retained': [for (final s in retained()) _warning(s)],
    });
  }

  JmaVolcanoSite _site(Map s) => JmaVolcanoSite(
    code: s['code'] as String,
    nameJp: s['nameJp'] as String,
    nameEn: s['nameEn'] as String,
    latitude: (s['latitude'] as num).toDouble(),
    longitude: (s['longitude'] as num).toDouble(),
    levelOperation: s['levelOperation'] as bool,
    alertLevel: s['alertLevel'] as int,
    hasWarning: s['hasWarning'] as bool,
    hasRecentInfo: s['hasRecentInfo'] as bool,
    hasRecentEruption: s['hasRecentEruption'] as bool,
    warningKindCode: s['warningKindCode'] as String?,
    warningKindName: s['warningKindName'] as String?,
    warningAlarm: s['warningAlarm'] as String?,
    warningReportTime: _date(s['warningReportTime']),
    infoHeadTitle: s['infoHeadTitle'] as String?,
    infoReportTime: _date(s['infoReportTime']),
    eruptionReportTime: _date(s['eruptionReportTime']),
    hasProvisionalInfo: s['hasProvisionalInfo'] as bool,
  );
  void _command(Map<String, dynamic> v, {Uint8List? body}) {
    if (_handle == 0) return;
    v['now'] = _clock.elapsedMilliseconds;
    final raw = jsonDecode(
      _bridge.command(
        _handle,
        utf8.encode(jsonEncode(v)).toJS,
        (body ?? Uint8List(0)).toJS,
      ),
    ) as Map;
    _timer?.cancel();
    _timer = null;
    if (raw['deadline'] case final int at) {
      final remaining = at - _clock.elapsedMilliseconds;
      _timer = Timer(
        Duration(milliseconds: remaining > 0 ? remaining : 0),
        () => _command({'op': 'tick'}),
      );
    }
    for (final row in (raw['events'] as List).cast<Map>()) {
      switch (row['type']) {
        case 'get':
          unawaited(_fetch(row));
        case 'clock':
          _dates(row);
        case 'sites':
          publish([for (final s in row['value'] as List) _site(s as Map)]);
        case 'done':
          _calls.remove(row['call'] as int)?.complete();
      }
    }
  }

  void dispose() {
    if (_handle == 0) return;
    _timer?.cancel();
    _timer = null;
    _finalizer.detach(this);
    _bridge.close(_handle);
    _handle = 0;
    for (final c in _calls.values) {
      c.complete();
    }
    _calls.clear();
  }
}
