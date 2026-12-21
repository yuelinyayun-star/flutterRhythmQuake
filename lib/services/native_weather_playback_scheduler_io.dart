import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'sources/native_station_core_library_io.dart';

/// FFI adapter for the Rust `WeatherPlaybackScheduler` state machine.
///
/// Windows and Android share this single native implementation with no Dart
/// playback state machine or silent fallback.
final class NativeWeatherPlaybackScheduler implements Finalizable {
  NativeWeatherPlaybackScheduler() {
    final _SchedulerApi api;
    try {
      api = _SchedulerApi.resolve();
    } catch (error) {
      throw StateError(
        'Could not start Rust weather playback scheduler: $error',
      );
    }
    _api = api;
    final handle = _api.open();
    if (handle == nullptr) {
      throw StateError(
        'Could not start Rust weather playback scheduler: null handle',
      );
    }
    _handle = handle;
    _finalizer.attach(this, _handle, detach: this);
  }

  static final NativeFinalizer _finalizer = NativeFinalizer(
    StationCoreLibrary.library
        .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
          'rq_weather_playback_scheduler_close',
        )
        .cast(),
  );

  late final _SchedulerApi _api;
  late final Pointer<Void> _handle;
  bool _closed = false;

  String? _source;
  int? _sourceKind;
  bool _supported = false;
  int _index = 0;
  bool _loading = false;
  bool _playing = false;
  bool _disposed = false;
  String? _error;

  String? get source => _source;
  int? get sourceKind => _sourceKind;
  bool get supported => _supported;
  int get index => _index;
  bool get loading => _loading;
  bool get playing => _playing;
  bool get disposed => _disposed;
  String? get error => _error;

  Map<String, dynamic> send(Map<String, Object?> command) {
    if (_closed) {
      return const <String, dynamic>{
        'actions': <Object?>[],
        'accepted': false,
        'decision': 'ignore',
      };
    }
    final payload = utf8.encode(jsonEncode(command));
    return using((arena) {
      final input = arena<Uint8>(payload.length)
        ..asTypedList(payload.length).setAll(0, payload);
      final outSize = arena<Size>();
      final output = _api.command(_handle, input, payload.length, outSize);
      if (output == nullptr) {
        throw StateError('Rust weather playback scheduler command failed');
      }
      try {
        final decoded =
            jsonDecode(utf8.decode(output.asTypedList(outSize.value)))
                as Map<String, dynamic>;
        final state = decoded['state'];
        if (state is Map<String, dynamic>) {
          _applyState(state);
        }
        return decoded;
      } finally {
        _api.freeBytes(output, outSize.value);
      }
    });
  }

  void _applyState(Map<String, dynamic> state) {
    _source = state['source'] as String?;
    _sourceKind = (state['sourceKind'] as num?)?.toInt();
    _supported = state['supported'] as bool? ?? false;
    _index = (state['index'] as num?)?.toInt() ?? 0;
    _loading = state['loading'] as bool? ?? false;
    _playing = state['playing'] as bool? ?? false;
    _disposed = state['disposed'] as bool? ?? false;
    _error = state['error'] as String?;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _disposed = true;
    _finalizer.detach(this);
    _api.close(_handle);
  }
}

final class _SchedulerApi {
  _SchedulerApi._({
    required this.open,
    required this.command,
    required this.freeBytes,
    required this.close,
  });

  final Pointer<Void> Function() open;
  final Pointer<Uint8> Function(
    Pointer<Void>,
    Pointer<Uint8>,
    int,
    Pointer<Size>,
  )
  command;
  final void Function(Pointer<Uint8>, int) freeBytes;
  final void Function(Pointer<Void>) close;

  static _SchedulerApi? _cached;

  static _SchedulerApi resolve() {
    final existing = _cached;
    if (existing != null) return existing;
    final lib = StationCoreLibrary.library;
    final resolved = _SchedulerApi._(
      open: lib.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'rq_weather_playback_scheduler_open',
      ),
      command: lib
          .lookupFunction<
            Pointer<Uint8> Function(
              Pointer<Void>,
              Pointer<Uint8>,
              Size,
              Pointer<Size>,
            ),
            Pointer<Uint8> Function(
              Pointer<Void>,
              Pointer<Uint8>,
              int,
              Pointer<Size>,
            )
          >('rq_weather_playback_scheduler_command'),
      freeBytes: lib
          .lookupFunction<
            Void Function(Pointer<Uint8>, Size),
            void Function(Pointer<Uint8>, int)
          >('rq_weather_playback_scheduler_free_bytes'),
      close: lib
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('rq_weather_playback_scheduler_close'),
    );
    _cached = resolved;
    return resolved;
  }
}
