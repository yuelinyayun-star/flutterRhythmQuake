import 'dart:isolate';

import '../debug/map_drag_trace.dart';
import '../hosted_catalogue_pollers.dart' show plainCatalogueValue;
import '../hosted_source_lists.dart' show encodeHostedList;
import '../quake_event_adapter.dart';
import 'api_json_decoder.dart';

// Only the existing hosted Android Wolfx socket uses this parser. The existing
// channel, reconnect counter, heartbeat, warning/event dispatch remain owned by
// WolfxService. A dedicated parser (not the official HTTP list writer's event
// loop) preserves wire order without making small EEWs wait for a JMA HTTP list.
typedef WolfxIngressFrame = ({
  String type,
  WolfxRoute route,
  Map<String,dynamic>? payload,
  String raw,
  TransferableTypedData? listBytes,
  Map<String,dynamic>? firstEntry,
});

class HostedWolfxIngress {
  HostedWolfxIngress(this.onFrame, this.onError);
  final void Function(int, WolfxIngressFrame) onFrame;
  final void Function(Object) onError;
  ReceivePort? _in;
  Isolate? _isolate;
  SendPort? _out;
  final _waiting = <(int, bool, String)>[];
  int _gen = 0;

  void add(int serial, bool publishCenc, String data) {
    final req = (serial,publishCenc,data);
    if (_out != null) {
      _out!.send(req);
      return;
    }
    _waiting.add(req);
    if (_in != null) return;
    final g = ++_gen;
    final rx = _in = ReceivePort();
    rx.listen((dynamic msg) {
      if (g != _gen) return;
      if (msg is SendPort) {
        _out = msg;
        for (final item in _waiting) { msg.send(item); }
        _waiting.clear();
      } else if (msg is (int,WolfxIngressFrame)) {
        onFrame(msg.$1,msg.$2);
      } else if (msg is (String,String) && msg.$1 == 'badFrame') {
        onError(msg.$2);
      } else {
        close();
        onError(StateError('Wolfx parser exited: $msg'));
      }
    });
    Isolate.spawn(_parseLoop, rx.sendPort, onExit: rx.sendPort,
        onError: rx.sendPort, debugName: 'rq.wolfx.ingress').then((i) {
      if (_gen == g) { _isolate=i; } else { i.kill(priority:Isolate.immediate); }
    }, onError: (Object error, StackTrace st) {
      if (_gen == g) { close(); onError(error); }
    });
  }

  void close() {
    ++_gen;
    _out=null;
    _in?.close(); _in=null;
    _waiting.clear();
    _isolate?.kill(priority:Isolate.immediate); _isolate=null;
  }

  static void _parseLoop(SendPort root) {
    final input = ReceivePort();
    root.send(input.sendPort);
    String? loggedCenc;
    int? lastSerial;
    input.listen((dynamic req) {
      final (serial, cenc, raw) = req as (int,bool,String);
      try {
        final frame = MapDragTrace.measure('RQ/wolfx.owner.decode', () => decodeWolfxSocketFrame(raw));
        if (frame == null) return;
        final data = frame.body;
        final type = data['type']?.toString() ?? '';
        TransferableTypedData? listBytes;
        Map<String,dynamic>? first, payload;
        if (frame.route == WolfxRoute.cencList || frame.route == WolfxRoute.jmaList) {
          final isCenc = frame.route == WolfxRoute.cencList;
          if (isCenc) {
            if (lastSerial != serial || loggedCenc != raw) {
              print('RAW >> Wolfx cenc_eqlist: $data'); loggedCenc=raw;
            }
            lastSerial=serial;
            if (data['No1'] is Map) first = plainCatalogueValue(data['No1']) as Map<String,dynamic>;
          }
          if (!isCenc || cenc) {
            listBytes = MapDragTrace.measure('RQ/wolfx.owner.list.$type', () {
              final items = isCenc ? QuakeEventAdapter.convertWolfxCencEqlist(data)
                  : QuakeEventAdapter.convertWolfxJmaEqlist(data);
              return items.isEmpty ? null : TransferableTypedData.fromList(
                [encodeHostedList((isCenc ? 'cenc':'jma',items))]);
            });
          }
        } else {
          payload = plainCatalogueValue(data) as Map<String,dynamic>;
        }
        root.send((serial, (type:type,route:frame.route,payload:payload,raw:raw,
            listBytes:listBytes,firstEntry:first)));
      } catch(e, st) {
        root.send(('badFrame', '$e\n$st'));
      }
    });
  }
}
