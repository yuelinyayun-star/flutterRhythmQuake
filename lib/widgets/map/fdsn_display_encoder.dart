import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

/// Display-only, ordered wire rows. The map isolate sends one transferable buffer
/// and at most the atlas's bounded list of label identities, never Feature maps.
class FdsnDisplayRows {
  FdsnDisplayRows(int capacity) : _data = ByteData(capacity * stride);
  static const stride = 32;
  final ByteData _data;
  int length = 0;
  void add(
    double lon,
    double lat,
    int shape,
    int rgb,
    int level,
    int? eventRgb,
    int labelIndex,
  ) {
    final i = length++ * stride;
    _data.setFloat64(i, lon, Endian.little);
    _data.setFloat64(i + 8, lat, Endian.little);
    _data.setUint32(i + 16, rgb, Endian.little);
    _data.setUint32(i + 20, eventRgb ?? 0, Endian.little);
    _data.setInt32(i + 24, labelIndex, Endian.little);
    _data.setInt16(i + 28, level, Endian.little);
    _data.setUint8(i + 30, shape);
    _data.setUint8(i + 31, eventRgb == null ? 0 : 1);
  }

  TransferableTypedData take() => TransferableTypedData.fromList([
    _data.buffer.asUint8List(0, length * stride),
  ]);
}

typedef FdsnEncodedFrame = ({String text, Uint8List bytes});

/// The text is retained for the public MapLibre source model; the C API receives
/// the worker's exact, already encoded UTF-8 bytes. Strings are immutable and
/// Dart's same-group isolates share them; the binary payload transfers ownership.
FdsnEncodedFrame encodeFdsnDisplayRows(ByteData rows, List<String> labels) {
  if (rows.lengthInBytes % FdsnDisplayRows.stride != 0) {
    throw const FormatException('FDSN render row alignment');
  }
  String hex(int argb) =>
      '#${(argb & 0xffffff).toRadixString(16).padLeft(6, '0')}';
  final colors = <int, String>{};
  final props = <Map<String, Object?>>[];
  for (var i = 0; i < rows.lengthInBytes; i += FdsnDisplayRows.stride) {
    final c = rows.getUint32(i + 16, Endian.little);
    final l = rows.getInt32(i + 24, Endian.little);
    final e = rows.getUint32(i + 20, Endian.little);
    props.add({
      'type': 'Feature',
      'geometry': {
        'type': 'Point',
        'coordinates': [
          rows.getFloat64(i, Endian.little),
          rows.getFloat64(i + 8, Endian.little),
        ],
      },
      'properties': {
        'img': 'rq_fdsn_shape_${rows.getUint8(i + 30)}',
        'c': colors[c] ??= hex(c),
        'sk': rows.getInt16(i + 28, Endian.little),
        if (rows.getUint8(i + 31) != 0) 'ec': colors[e] ??= hex(e),
        if (l >= 0) 'lbl': labels[l],
      },
    });
  }
  final text = jsonEncode({'type': 'FeatureCollection', 'features': props});
  return (text: text, bytes: utf8.encode(text));
}

class FdsnDisplayEncoder {
  ReceivePort? _port;
  Isolate? _worker;
  Future<SendPort>? _starting;
  Completer<SendPort>? _ready;
  Completer<FdsnEncodedFrame>? _job;
  bool _disposed = false;
  Future<SendPort> _start() {
    final ready = _ready = Completer<SendPort>();
    final port = _port = ReceivePort();
    port.listen((dynamic response) {
      if (response is SendPort) {
        if (!ready.isCompleted) ready.complete(response);
      } else if (response case (String text, TransferableTypedData bytes)) {
        final job = _job;
        _job = null;
        job?.complete((text: text, bytes: bytes.materialize().asUint8List()));
      } else {
        final err = StateError('FDSN display worker failed: $response');
        if (!ready.isCompleted) ready.completeError(err);
        final job = _job;
        _job = null;
        job?.completeError(err);
        _worker?.kill(priority: Isolate.immediate);
        _worker = null;
        port.close();
        _starting = null;
      }
    });
    Isolate.spawn(
      _entry,
      port.sendPort,
      debugName: 'fdsn-display-encoder',
      onError: port.sendPort,
      onExit: port.sendPort,
    ).then(
      (isolate) {
        if (_disposed) {
          isolate.kill(priority: Isolate.immediate);
        } else {
          _worker = isolate;
        }
      },
      onError: (Object err, StackTrace stack) {
        if (!ready.isCompleted) ready.completeError(err, stack);
        port.close();
        _starting = null;
      },
    );
    return ready.future;
  }

  Future<FdsnEncodedFrame> encode(
    FdsnDisplayRows rows,
    List<String> labels,
  ) async {
    if (_disposed) throw StateError('FDSN display encoder disposed');
    final port = await (_starting ??= _start());
    if (_disposed || _job != null)
      throw StateError('FDSN display job is not admissible');
    final job = _job = Completer<FdsnEncodedFrame>();
    port.send((rows.take(), labels));
    return job.future;
  }

  static void _entry(SendPort parent) {
    final inPort = ReceivePort();
    parent.send(inPort.sendPort);
    inPort.listen((dynamic message) {
      final (bytes, labels) = message as (TransferableTypedData, List<String>);
      final frame = encodeFdsnDisplayRows(
        bytes.materialize().asByteData(),
        labels,
      );
      parent.send((frame.text, TransferableTypedData.fromList([frame.bytes])));
    });
  }

  void dispose() {
    _disposed = true;
    final err = StateError('FDSN display encoder disposed');
    final ready = _ready;
    if (ready != null && !ready.isCompleted) ready.completeError(err);
    final job = _job;
    _job = null;
    job?.completeError(err);
    _port?.close();
    _worker?.kill(priority: Isolate.immediate);
  }
}
