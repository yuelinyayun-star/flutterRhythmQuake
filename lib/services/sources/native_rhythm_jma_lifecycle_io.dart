import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../models/source_status.dart';
import 'native_station_core_library_io.dart';

/// Executes only socket I/O. The Rust owner decides when to open, stop, ping,
/// expire the handshake, reconnect, and accept a callback from a generation.
final class NativeRhythmJmaLifecycle implements Finalizable {
  NativeRhythmJmaLifecycle({
    required bool information,
    required this.uri,
    required this.openSocket,
    required this.onStatus,
    required this.onFrame,
    required bool manualClock,
  }) {
    final weak = WeakReference(this);
    _port = RawReceivePort(
      Zone.current.bindUnaryCallback<void, Object?>(
        (_) => weak.target?._drain(),
      ),
    );
    try {
      _handle = _api.open(
        _port.sendPort.nativePort,
        NativeApi.postCObject.cast(),
        information ? 1 : 0,
        manualClock ? 1 : 0,
      );
      if (_handle == nullptr) {
        throw StateError('Native Rhythm JMA lifecycle unavailable');
      }
      _finalizer.attach(this, _handle, detach: this);
      _portFinalizer.attach(this, _port, detach: this);
    } catch (_) {
      _port.close();
      rethrow;
    }
  }

  static bool get supported => StationCoreLibrary.supported;
  static final _api = _Bindings();
  static final _finalizer = NativeFinalizer(_api.closePointer);
  static final _portFinalizer = Finalizer<RawReceivePort>(
    (port) => port.close(),
  );

  final Uri uri;
  final WebSocketChannel Function(Uri) openSocket;
  final void Function(SourceStatus) onStatus;
  final void Function(dynamic) onFrame;
  late final RawReceivePort _port;
  Pointer<Void> _handle = nullptr;
  WebSocketChannel? _socket;
  StreamSubscription<dynamic>? _subscription;
  int _socketGeneration = 0;
  bool _draining = false;

  void start() => _command(0);
  void stop() => _command(1);

  void advanceForTest(Duration elapsed) {
    _command(6, elapsed.inMicroseconds);
  }

  void _command(int action, [int value = 0]) {
    if (_handle == nullptr) return;
    if (_api.apply(_handle, action, value) != 1) {
      throw StateError('Native Rhythm JMA lifecycle operation rejected');
    }
    _drain();
  }

  bool _owns(int generation, {required bool ready}) =>
      _handle != nullptr && _api.apply(_handle, ready ? 5 : 4, generation) == 1;

  void _drain() {
    if (_handle == nullptr || _draining) return;
    _draining = true;
    try {
      using((arena) {
        final tag = arena<Uint64>();
        while (_handle != nullptr) {
          final command = _api.take(_handle, tag);
          if (command == 0) break;
          final generation = tag.value;
          switch (command) {
            case 1:
              onStatus(SourceStatus.connecting);
            case 2:
              onStatus(SourceStatus.connected);
            case 3:
              onStatus(SourceStatus.error);
            case 4:
              onStatus(SourceStatus.disconnected);
            case 5:
              if (_owns(generation, ready: false)) {
                unawaited(_open(generation));
              }
            case 6:
              if (generation == _socketGeneration) _closeSocket();
            case 7:
              if (generation == _socketGeneration &&
                  _owns(generation, ready: true)) {
                _socket?.sink.add(_api.ping);
              }
          }
        }
      });
    } finally {
      _draining = false;
    }
  }

  Future<void> _open(int generation) async {
    try {
      final channel = openSocket(uri);
      _socket = channel;
      _socketGeneration = generation;
      await channel.ready;
      _command(2, generation);
      if (_owns(generation, ready: true)) {
        _subscription = channel.stream.listen(
          (message) {
            if (_owns(generation, ready: true)) onFrame(message);
          },
          onError: (_, _) => _command(3, generation),
          onDone: () => _command(3, generation),
          cancelOnError: true,
        );
      }
    } catch (_) {
      _command(3, generation);
    }
  }

  void _closeSocket() {
    final subscription = _subscription;
    final socket = _socket;
    _subscription = null;
    _socket = null;
    _socketGeneration = 0;
    if (subscription != null) unawaited(subscription.cancel());
    if (socket != null) unawaited(socket.sink.close());
  }

  void dispose() {
    if (_handle == nullptr) return;
    _port.close();
    _finalizer.detach(this);
    _portFinalizer.detach(this);
    _api.close(_handle);
    _handle = nullptr;
    _closeSocket();
  }
}

final class _Bindings {
  final lib = StationCoreLibrary.library;
  late final open = lib
      .lookupFunction<
        Pointer<Void> Function(Int64, Pointer<Void>, Uint32, Uint32),
        Pointer<Void> Function(int, Pointer<Void>, int, int)
      >('rq_rhythm_jma_lifecycle_open');
  late final apply = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Uint32, Uint64),
        int Function(Pointer<Void>, int, int)
      >('rq_rhythm_jma_lifecycle_apply');
  late final take = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Pointer<Uint64>),
        int Function(Pointer<Void>, Pointer<Uint64>)
      >('rq_rhythm_jma_lifecycle_take');
  late final _ping = lib
      .lookupFunction<
        Pointer<Utf8> Function(Pointer<Size>),
        Pointer<Utf8> Function(Pointer<Size>)
      >('rq_rhythm_jma_lifecycle_ping');
  late final ping = using((arena) {
    final size = arena<Size>();
    final pointer = _ping(size);
    return pointer.toDartString(length: size.value);
  });
  late final closePointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_rhythm_jma_lifecycle_close',
      );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
}
