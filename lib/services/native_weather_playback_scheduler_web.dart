import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

@JS('__rqWeatherPlaybackWasm')
external JSObject? get _wasmBridge;

/// Web adapter for the same default Rust/Wasm scheduler as native playback.
/// The browser must complete the media capability probe before Dart starts.
/// No Dart playback state machine is used when the artifact is missing.
final class NativeWeatherPlaybackScheduler {
  NativeWeatherPlaybackScheduler() {
    final bridge = _wasmBridge;
    if (bridge == null) {
      throw UnsupportedError(
        'Rust/Wasm weather playback media was not initialized',
      );
    }
    final ready = bridge.getProperty<JSAny?>('ready'.toJS);
    if (ready == null || !(ready as JSBoolean).toDart) {
      final err = bridge.getProperty<JSAny?>('error'.toJS);
      final reason = err != null ? (err as JSString).toDart : 'Wasm not ready';
      throw StateError(
        'Could not start Rust/Wasm weather playback scheduler: $reason',
      );
    }
    _bridge = bridge;
    try {
      _handle = _bridge.callMethod<JSNumber>('open'.toJS).toDartInt;
    } catch (error) {
      throw StateError(
        'Could not start Rust/Wasm weather playback scheduler: $error',
      );
    }
    if (_handle == 0) {
      throw StateError(
        'Could not start Rust/Wasm weather playback scheduler: null handle',
      );
    }
  }

  late final JSObject _bridge;
  late final int _handle;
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
    final raw = _bridge
        .callMethod<JSString>(
          'command'.toJS,
          _handle.toJS,
          jsonEncode(command).toJS,
        )
        .toDart;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final state = decoded['state'];
    if (state is Map<String, dynamic>) {
      _applyState(state);
    }
    return decoded;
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
    _bridge.callMethod<JSAny?>('close'.toJS, _handle.toJS);
  }
}
