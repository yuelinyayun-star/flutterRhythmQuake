import 'dart:isolate';
import 'package:flutter/services.dart';
import '../debug/map_drag_trace.dart';
import '../foreground_station_payload.dart';
import '../ntp_service.dart';
import 'nied_yahoo_service.dart';

/// The HTTP client, mutable stations and per-frame projection are owned here.
/// The host retains each fallback payload until the existing archive/lease ACK.
class HostedYahooSourceWorker {
  HostedYahooSourceWorker(this.frame, this.status, this.fallback);
  final void Function(Map<String,dynamic>, bool, TransferableTypedData?) frame;
  final void Function(bool) status;
  final void Function() fallback;
  ReceivePort? _rx;
  Isolate? _worker;
  int _generation = 0;
  void start() {
    if (_rx != null) return;
    final gen = ++_generation;
    final rx = _rx = ReceivePort();
    rx.listen((dynamic message) {
      if (gen != _generation) return;
      if (message is SendPort) {
        message.send(NtpService().now);
      } else if (message is bool) {
        status(message);
      } else if (message is (Map<String,dynamic>, bool, TransferableTypedData?)) {
        frame(message.$1, message.$2, message.$3);
      } else if (message == null || message is List) {
        stop();
        fallback();
      }
    });
    Isolate.spawn(_main, rx.sendPort, onError: rx.sendPort,
        onExit: rx.sendPort, debugName: 'rq-yahoo-source-owner').then((w) {
      if (_generation == gen) { _worker = w; } else { w.kill(priority: Isolate.immediate); }
    }, onError: (Object e) {
      if (_generation == gen) { stop(); fallback(); }
    });
  }
  void stop() {
    _generation++;
    _rx?.close();
    _rx = null;
    _worker?.kill(priority: Isolate.immediate);
    _worker = null;
  }
  static void _main(SendPort host) {
    final yahoo = NiedYahooService();
    yahoo.hostClock = () async {
      // Read the authoritative service clock on each original request tick.
      final rp = ReceivePort();
      try { host.send(rp.sendPort); return (await rp.first) as DateTime; }
      finally { rp.close(); }
    };
    yahoo.onStatusChanged = host.send;
    yahoo.stationEvents.listen((event) {
      MapDragTrace.measure('RQ/stations.yahooOwner.ingressPrepare', () {
        final payload = ForegroundStationPayload.nied(event.stations, source:'yahoo', includeTrackingHistory:false);
        TransferableTypedData? packed;
        if (!event.catalogueOnly) {
          // Encode only rows, not detection: the existing owner still performs detection.
          final bytes = const StandardMessageCodec().encodeMessage(payload['stations'])!;
          packed = TransferableTypedData.fromList([bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes)]);
        }
        // Packed rows already contain every input field. Never post a second
        // mutable station map across the isolate boundary for normal observations.
        host.send((event.catalogueOnly ? payload : <String,dynamic>{
          'kind':'nied','source':'yahoo','stations':const <Object?>[],
        }, event.catalogueOnly, packed));
      });
    });
    yahoo.start();
  }
}
