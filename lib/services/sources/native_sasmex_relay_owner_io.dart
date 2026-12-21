import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:io';

import 'package:web_socket_channel/web_socket_channel.dart';

import '../../models/source_status.dart';
import 'native_station_core_library_io.dart';
import 'source_socket.dart';

/// The shared transport executes commands; it has no SASMEX retry or ping timer.
final class NativeSasmexRelayOwner implements Finalizable {
  NativeSasmexRelayOwner({
    required this.url,
    required this.prepare,
    required this.onStatus,
    required this.onMessage,
    this.socketFactory,
  }) {
    try {
      _api.create;
      _api.control;
      _api.take;
      _api.close;
    } on ArgumentError catch (error) {
      throw StateError('Required native SASMEX relay ABI unavailable: $error');
    }
    final weak = WeakReference(this);
    _port = RawReceivePort(
      Zone.current.bindUnaryCallback<void, Object?>(
        (_) => weak.target?._drain(),
      ),
    );
    try {
      _handle = _api.create(
        _port.sendPort.nativePort,
        NativeApi.postCObject.cast(),
      );
      if (_handle == nullptr) {
        throw StateError('Could not open SASMEX relay owner');
      }
      _finalizer.attach(this, _handle, detach: this);
      _portFinalizer.attach(this, _port, detach: this);
    } catch (_) {
      _port.close();
      rethrow;
    }
  }

  static bool get enabled =>
      StationCoreLibrary.supported &&
      (Platform.isWindows ||
          const bool.fromEnvironment('RQ_NATIVE_SASMEX_RELAY_OWNER'));
  static final _api = _Bindings();
  static final _finalizer = NativeFinalizer(_api.closePointer);
  static final _portFinalizer = Finalizer<RawReceivePort>((p) => p.close());
  final String url;
  final Future<void> Function() prepare;
  final void Function(SourceStatus) onStatus;
  final void Function(Object?) onMessage;
  final WebSocketChannel Function(Uri)? socketFactory;
  late final RawReceivePort _port;
  Pointer<Void> _handle = nullptr;
  bool _disposed = false, _draining = false;
  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  int? _epoch;

  void connect() => _control(1);
  void disconnect() => _control(5);

  void _control(int op, [int epoch = 0]) {
    if (_disposed) return;
    if (_api.control(_handle, op, epoch) == 0) {
      throw StateError('SASMEX relay command rejected');
    }
    _drain();
  }

  Future<void> _prepare(int epoch) async {
    try {
      await prepare();
      _control(2, epoch);
    } catch (_) {
      _control(4, epoch);
    }
  }

  Future<void> _open(int epoch) async {
    try {
      final uri = Uri.parse(url);
      final channel = socketFactory?.call(uri) ?? connectSourceSocket(uri);
      _channel = channel;
      _epoch = epoch;
      await channel.ready;
      if (_disposed || _epoch != epoch || !identical(_channel, channel)) return;
      _control(3, epoch);
      if (_disposed || _epoch != epoch || !identical(_channel, channel)) return;
      _subscription = channel.stream.listen(
        (message) {
          if (!_disposed &&
              _epoch == epoch &&
              identical(_channel, channel) &&
              _api.control(_handle, 6, epoch) == 2) {
            onMessage(message);
          }
        },
        onError: (Object _) => _control(4, epoch),
        onDone: () => _control(4, epoch),
        cancelOnError: true,
      );
    } catch (_) {
      _control(4, epoch);
    }
  }

  void _close() {
    final sub = _subscription;
    final channel = _channel;
    _subscription = null;
    _channel = null;
    _epoch = null;
    if (sub != null) unawaited(sub.cancel());
    if (channel != null) unawaited(channel.sink.close());
  }

  void _drain() {
    if (_disposed || _draining) return;
    _draining = true;
    try {
      while (!_disposed) {
        final data = _api.take(_handle);
        if (data == 0) break;
        final epoch = data >> 8;
        switch (data & 0xff) {
          case 1:
            onStatus(SourceStatus.connecting);
          case 2:
            onStatus(SourceStatus.connected);
          case 3:
            onStatus(SourceStatus.error);
          case 4:
            onStatus(SourceStatus.disconnected);
          case 5:
            unawaited(_prepare(epoch));
          case 6:
            unawaited(_open(epoch));
          case 7:
            if (_epoch == epoch) _close();
          case 8:
            if (_epoch == epoch) _channel?.sink.add('{"type":"ping"}');
        }
      }
    } finally {
      _draining = false;
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _close();
    _port.close();
    _finalizer.detach(this);
    _portFinalizer.detach(this);
    _api.close(_handle);
    _handle = nullptr;
  }
}

class _Bindings {
  final lib = StationCoreLibrary.library;
  late final create = lib
      .lookupFunction<
        Pointer<Void> Function(Int64, Pointer<Void>),
        Pointer<Void> Function(int, Pointer<Void>)
      >('rq_sasmex_relay_create');
  late final control = lib
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Uint32, Uint64),
        int Function(Pointer<Void>, int, int)
      >('rq_sasmex_relay_control');
  late final take = lib
      .lookupFunction<
        Uint64 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('rq_sasmex_relay_take');
  late final closePointer = lib
      .lookup<NativeFunction<Void Function(Pointer<Void>)>>(
        'rq_sasmex_relay_close',
      );
  late final close = closePointer.asFunction<void Function(Pointer<Void>)>();
}
