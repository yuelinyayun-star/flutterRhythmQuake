import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _TraceEnabled = Bool Function();
typedef _TraceBegin = Void Function(Pointer<Utf8>);
typedef _TraceEnd = Void Function();

final _trace = _AndroidTrace.tryLoad();

final class _AndroidTrace {
  _AndroidTrace(DynamicLibrary library)
    : enabled = library.lookupFunction<_TraceEnabled, bool Function()>(
        'ATrace_isEnabled',
      ),
      enter = library.lookupFunction<_TraceBegin, void Function(Pointer<Utf8>)>(
        'ATrace_beginSection',
      ),
      exit = library.lookupFunction<_TraceEnd, void Function()>(
        'ATrace_endSection',
      );

  final bool Function() enabled;
  final void Function(Pointer<Utf8>) enter;
  final void Function() exit;
  // The fixed diagnostic labels live for the lifetime of this process.
  final labels = <String, Pointer<Utf8>>{};

  static _AndroidTrace? tryLoad() {
    if (!Platform.isAndroid) return null;
    try {
      return _AndroidTrace(DynamicLibrary.open('libandroid.so'));
    } on ArgumentError {
      return null;
    }
  }
}

bool begin(String label) {
  final trace = _trace;
  if (trace == null || !trace.enabled()) return false;
  trace.enter(trace.labels.putIfAbsent(label, () => label.toNativeUtf8()));
  return true;
}

void end() => _trace?.exit();
