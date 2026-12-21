import 'dart:io';
import 'package:flutter/services.dart' show BasicMessageChannel, JSONMessageCodec;

/// Transitional UI-to-host contract. There is no Dart FFI, worker isolate,
/// buffer management, synthesis or retry path here.
abstract final class NativeWindowsTts {
  static bool get supported => Platform.isWindows;

  static const _probeChannel = BasicMessageChannel<Object?>(
    'rhythmquake/windows_sapi/probe_v1', JSONMessageCodec(),
  );
  static const _control = BasicMessageChannel<Object?>(
    'rhythmquake/windows_sapi/control_v1', JSONMessageCodec(),
  );

  static Future<Map<String, dynamic>> probe() async {
    if (!supported) throw UnsupportedError('Native Windows speech probe unavailable');
    final result = await _probeChannel.send(null);
    if (result is! Map) throw StateError('Native Windows speech probe returned no response');
    return Map<String, dynamic>.from(result);
  }

  static Future<void> synthesize({
    required String text, required String file, required int rate,
    required int volume, required String voice,
  }) async {
    if (!supported) throw UnsupportedError('Native Windows SAPI synthesis unavailable');
    final r = await _control.send({
      'text':text,'file':file,'rate':rate,'volume':volume,'voice':voice,
    });
    if (r is! Map || r['ok'] != true) {
      throw StateError(r is Map ? (r['error']?.toString() ?? 'Windows SAPI synthesis failed')
          : 'Windows SAPI host returned no synthesis response');
    }
  }

  static Future<int> _number(String op) async {
    if (!supported) return 0;
    final r=await _control.send(op);
    if (r is! int) throw StateError(r is Map ? (r['error']?.toString() ?? 'Windows SAPI host failed') : 'Windows SAPI host returned no numeric response');
    return r;
  }
  static Future<int> cancelActive() => _number('cancelActive');
  static Future<int> abort() => _number('abort');
  static Future<int> get outputs => _number('outputs');
}
