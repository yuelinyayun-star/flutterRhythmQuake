import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'vector_basemap_local_tile_bridge.dart';

bool get isLocalTileBridgeSupported => true;

class _LoopbackTileServer {
  static final _LoopbackTileServer instance = _LoopbackTileServer._();
  _LoopbackTileServer._();

  final Map<String, LocalTileHandler> _handlers = {};
  final String _token = _generateToken();
  HttpServer? _server;
  Future<HttpServer>? _starting;

  static String _generateToken() {
    final rng = math.Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < 16; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  Future<HttpServer> _ensureStarted() {
    final existing = _server;
    if (existing != null) return Future.value(existing);
    return _starting ??= HttpServer.bind(InternetAddress.loopbackIPv4, 0).then(
      (server) {
        _server = server;
        server.listen(
          _handleRequest,
          onError: (Object error) {
            debugPrint('VectorBasemapLocalTileBridge error: $error');
          },
        );
        return server;
      },
    );
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      if (request.method != 'GET') {
        request.response.statusCode = HttpStatus.methodNotAllowed;
        await request.response.close();
        return;
      }
      // Expected path: /t/<token>/<key>/<z>/<x>/<y>
      final segments = request.uri.pathSegments;
      if (segments.length != 6 ||
          segments[0] != 't' ||
          segments[1] != _token) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final handler = _handlers[segments[2]];
      final z = int.tryParse(segments[3]);
      final x = int.tryParse(segments[4]);
      final y = int.tryParse(segments[5]);
      if (handler == null || z == null || x == null || y == null) {
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }
      final result = await handler(z, x, y);
      if (result == null || result.bytes.isEmpty) {
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }
      request.response.statusCode = HttpStatus.ok;
      request.response.headers.set(
        HttpHeaders.contentTypeHeader,
        result.contentType,
      );
      request.response.headers.set(
        HttpHeaders.cacheControlHeader,
        'public, max-age=300',
      );
      request.response.headers.contentLength = result.bytes.length;
      request.response.add(result.bytes);
      await request.response.close();
    } catch (_) {
      try {
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<String> register(String key, LocalTileHandler handler) async {
    _handlers[key] = handler;
    final server = await _ensureStarted();
    final safeKey = Uri.encodeComponent(key);
    return 'http://127.0.0.1:${server.port}/t/$_token/$safeKey/{z}/{x}/{y}';
  }

  void unregister(String key) {
    _handlers.remove(key);
  }
}

Future<String?> registerLocalTileHandler(
  String key,
  LocalTileHandler handler,
) => _LoopbackTileServer.instance.register(key, handler);

void unregisterLocalTileHandler(String key) =>
    _LoopbackTileServer.instance.unregister(key);
