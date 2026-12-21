import 'dart:js_interop';
import 'dart:typed_data';

import '../../services/vector_basemap_local_tile_bridge.dart';

const _scheme = 'rq-weather';
final _frames = <String, LocalTileHandler>{};
bool _installed = false;

@JS('maplibregl.addProtocol')
external void _addProtocol(String scheme, JSFunction handler);

extension type _TileRequest(JSObject _) implements JSObject {
  external String get url;
}

extension type _AbortController(JSObject _) implements JSObject {
  external _AbortSignal get signal;
}

extension type _AbortSignal(JSObject _) implements JSObject {
  external bool get aborted;
}

extension type _TileResponse._(JSObject _) implements JSObject {
  external factory _TileResponse({required JSArrayBuffer data});
}

String register(String key, LocalTileHandler handler) {
  if (!_installed) {
    _addProtocol(_scheme, _load.toJS);
    _installed = true;
  }
  _frames[key] = handler;
  return '$_scheme://tiles/$key/{z}/{x}/{y}';
}

void unregister(String key) => _frames.remove(key);

JSPromise<_TileResponse> _load(_TileRequest request, _AbortController abort) =>
    _loadTile(request.url, abort).toJS;

Future<_TileResponse> _loadTile(String url, _AbortController abort) async {
  final parts = Uri.parse(url).pathSegments;
  final handler = parts.length == 4 ? _frames[parts.first] : null;
  if (handler == null || abort.signal.aborted) {
    throw StateError('Weather tile frame is no longer active');
  }
  final tile = await handler(
    int.parse(parts[1]),
    int.parse(parts[2]),
    int.parse(parts[3]),
  );
  if (abort.signal.aborted || !identical(_frames[parts.first], handler)) {
    throw StateError('Weather tile request was retired');
  }
  if (tile == null || tile.bytes.isEmpty) {
    throw StateError('Weather tile unavailable: $url');
  }
  return _TileResponse(data: Uint8List.fromList(tile.bytes).buffer.toJS);
}
