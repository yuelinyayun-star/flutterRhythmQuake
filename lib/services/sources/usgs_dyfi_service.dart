import 'source_http_client.dart';

import 'dart:async';

import 'api_json_decoder.dart';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../../core/utils/quake_time.dart';
import '../../models/quake_message.dart';
import '../../models/usgs_dyfi.dart';
import '../native_dyfi_grid.dart';
import 'usgs_automatic_product_expiry.dart';
import 'native_usgs_dyfi_http_stub.dart'
    if (dart.library.io) 'native_usgs_dyfi_http_io.dart';

typedef _DetailKey = (String, int?, String?);

/// DYFI products observe the official catalogue, independently of quake alerts.
class UsgsDyfiService extends ChangeNotifier {
  UsgsDyfiService({
    http.Client? client,
    int Function()? elapsedUs,
    this.nativeCellsForTest,
  }) : _client = client ?? createSourceHttpClient() {
    NativeUsgsDyfiHttp.requireAbi();
    _expiry = UsgsAutomaticProductExpiry(() {
      _automatic = null;
      notifyListeners();
    }, elapsedUs: elapsedUs);
  }
  static int _policy(int op, int a, int b, int fallback) =>
      NativeUsgsDyfiHttp.enabled
          ? NativeUsgsDyfiHttp.apply(op, a, b)
          : fallback;

  static bool _compare(int op, double a, double b, bool Function() fallback) =>
      NativeUsgsDyfiHttp.enabled
          ? NativeUsgsDyfiHttp.compare(op, a, b) == 1
          : fallback();

  static bool _notOlder(int a, int b) =>
      _policy(1, a, b, a >= b ? 1 : 0) == 1;

  bool _currentSelection(int serial) =>
      _policy(2, serial, _selectionSerial, serial == _selectionSerial ? 1 : 0) == 1;

  static bool _ok(int status) => _policy(0, status, 0, status == 200 ? 1 : 0) == 1;
  static Duration get _timeout => Duration(seconds: _policy(5, 0, 0, 20));

  final http.Client _client;
  final bool? nativeCellsForTest;
  String? _nativeCellsAbiError;
  String? get nativeCellsAbiError => _nativeCellsAbiError;
  bool get _nativeCells =>
      NativeDyfiGrid.cellsCandidateAvailable &&
      (nativeCellsForTest ?? NativeDyfiGrid.cellsSelectedByBuild);
  final Map<String, QuakeMessage> _events = {};
  final Map<String, UsgsDyfiFrame> _frames = {};
  final Map<String, _DetailKey> _versions = {};
  final Map<String, String> _announced = {}, _errors = {};
  final Map<_DetailKey, Future<UsgsDyfiFrame?>> _requests = {};
  int _catalogRevision = 0;

  static _DetailKey _key(QuakeMessage e) =>
      (e.eventId, e.usgsUpdated, e.usgsDetailUrl);
  final Set<String> _baseline = {};
  bool _primed = false, _disposed = false, _showSelected = true;
  double _threshold = 0;
  int _selectionSerial = 0;
  QuakeMessage? _selected;
  UsgsDyfiFrame? _automatic, _manual;
  late final UsgsAutomaticProductExpiry _expiry;
  String? status;
  UsgsDyfiFrame? get automaticFrame => _automatic;
  UsgsDyfiFrame? get manualFrame => _manual;
  UsgsDyfiFrame? get frame => _selected != null ? _manual : _automatic;
  void recheckAutomaticExpiry() => _expiry.recheck();
  bool _passes(QuakeMessage e) =>
      _compare(0, e.magnitude, _threshold,
          () => _threshold >= 0 && (_threshold == 0 || e.magnitude >= _threshold));

  QuakeMessage _resolve(QuakeMessage event) {
    final exact = _events[event.eventId];
    if (exact != null) return exact;
    final matches = _events.values.where((e) {
      if (!e.eventId.endsWith(event.eventId)) return false;
      final ms = QuakeTime.eventInstantUtc(e)
          .difference(QuakeTime.eventInstantUtc(event))
          .inMilliseconds;
      return _policy(6, ms, 0, ms.abs() <= 1000 ? 1 : 0) == 1 &&
          _compare(1, e.latitude, event.latitude,
              () => (e.latitude - event.latitude).abs() <= .011) &&
          _compare(1, e.longitude, event.longitude,
              () => (e.longitude - event.longitude).abs() <= .011);
    });
    return matches.length == 1 ? matches.single : event;
  }

  UsgsDyfiFrame? frameFor(QuakeMessage event) {
    final resolved = _resolve(event);
    return _passes(resolved) ? _frames[resolved.eventId] : null;
  }

  String? errorFor(QuakeMessage event) => _errors[_resolve(event).eventId];

  void setMagnitudeFilter(double threshold) {
    if (_disposed || threshold == _threshold) return;
    _threshold = threshold;
    if (_automatic != null && !_passes(_resolve(_automatic!.event))) {
      _automatic = null;
      _expiry.cancel();
    }
    if (_selected != null && !_passes(_resolve(_selected!))) {
      ++_selectionSerial;
      _manual = null;
      status = null;
    } else if (_selected != null && _showSelected && _manual == null) {
      unawaited(select(_selected));
    }
    notifyListeners();
  }

  Future<void> observe(List<QuakeMessage> events) async {
    if (_disposed) return;
    final eligible = events
        .where(
          (e) => e.source == QuakeSourceType.usgs && e.usgsDetailUrl != null,
        )
        .toList();
    if (eligible.isEmpty) return;
    // The latest non-empty catalogue owns asynchronous commits and eviction.
    final revision = ++_catalogRevision;
    if (!_primed) {
      _primed = true;
      _baseline.addAll(
        eligible
            .where(
              (e) => e.usgsProductTypes?.split(',').contains('dyfi') == true,
            )
            .map((e) => e.eventId),
      );
    }
    for (final e in eligible) {
      final old = _events[e.eventId];
      if (old == null || _notOlder(e.usgsUpdated ?? 0, old.usgsUpdated ?? 0)) {
        _events[e.eventId] = e;
      }
    }
    if (_automatic != null && !_passes(_resolve(_automatic!.event))) {
      _automatic = null;
      _expiry.cancel();
      notifyListeners();
    }
    if (_manual != null && !_passes(_resolve(_manual!.event))) {
      ++_selectionSerial;
      _manual = null;
      status = null;
      notifyListeners();
    }
    if (_disposed || revision != _catalogRevision) return;
    final selected = _selected;
    if (selected != null && _showSelected &&
        selected.source == QuakeSourceType.usgs) {
      final latest = _resolve(selected);
      if (_key(latest) != _key(selected) && _passes(latest)) {
        unawaited(select(latest));
      }
    }
    final candidates = eligible
        .map(_resolve)
        .where(_passes)
        .where(
          (e) =>
              e.usgsProductTypes?.split(',').contains('dyfi') == true ||
              _frames.containsKey(e.eventId),
        )
        .take(_policy(3, 0, 0, 50))
        .toList();
    final blockSize = _policy(4, 0, 0, 3);
    for (
      var offset = 0;
      offset < candidates.length && !_disposed;
      offset += blockSize
    ) {
      if (revision != _catalogRevision) return;
      await Future.wait(
        candidates.skip(offset).take(blockSize).map((e) => _refresh(e, revision)),
      );
    }
    if (_disposed || revision != _catalogRevision) return;
    final keep = eligible.map((e) => e.eventId).toSet();
    if (_selected != null) keep.add(_resolve(_selected!).eventId);
    if (_automatic != null) keep.add(_automatic!.event.eventId);
    _events.removeWhere((id, _) => !keep.contains(id));
    _frames.removeWhere((id, _) => !keep.contains(id));
    _versions.removeWhere((id, _) => !keep.contains(id));
    _announced.removeWhere((id, _) => !keep.contains(id));
    _errors.removeWhere((id, _) => !keep.contains(id));
    _baseline.removeWhere((id) => !keep.contains(id));
  }

  void _commit(QuakeMessage event, UsgsDyfiFrame? result) {
    _errors.remove(event.eventId);
    if (result == null) {
      _frames.remove(event.eventId);
    } else {
      _frames[event.eventId] = result;
    }
  }

  Future<void> _refresh(QuakeMessage event, int revision) async {
    final id = event.eventId;
    if (_versions[id] == _key(event)) return;
    try {
      final result = await _request(event);
      if (_disposed || revision != _catalogRevision || !_passes(_resolve(event))) {
        return;
      }
      _commit(event, result);
      _versions[id] = _key(event);
      final baseline = _baseline.remove(id);
      if (result == null) {
        _announced.remove(id);
        if (_automatic?.event.eventId == id) {
          _automatic = null;
          _expiry.cancel();
        }
        if (_manual?.event.eventId == id) _manual = null;
      } else {
        if (_showSelected &&
            _selected != null &&
            _resolve(_selected!).eventId == id) {
          _manual = result;
          status = null;
        }
        if (!baseline && _announced[id] != result.product.identity) {
          if (_automatic == null ||
              _notOlder(result.product.updated.microsecondsSinceEpoch,
                  _automatic!.product.updated.microsecondsSinceEpoch)) {
            _automatic = result;
            _expiry.start();
          }
        }
        _announced[id] = result.product.identity;
      }
      notifyListeners();
    } catch (_) {
      if (_disposed || revision != _catalogRevision) return;
      _errors[id] = 'DYFI 加载失败，点击可重试';
      notifyListeners();
    }
  }

  Future<void> select(QuakeMessage? event, {bool showProduct = true}) async {
    final serial = ++_selectionSerial;
    _selected = event;
    _showSelected = showProduct;
    status = null;
    if (event == null || event.source != QuakeSourceType.usgs || !showProduct) {
      _manual = null;
      notifyListeners();
      return;
    }
    event = _resolve(event);
    _selected = event;
    if (!_passes(event)) {
      _manual = null;
      notifyListeners();
      return;
    }
    _manual = _frames[event.eventId];
    status = _manual == null ? '正在加载 USGS DYFI' : null;
    notifyListeners();
    try {
      final result = await _request(event);
      if (_disposed ||
          !_currentSelection(serial) ||
          !_passes(_resolve(event))) {
        return;
      }
      _commit(event, result);
      _manual = result;
      status = result == null ? 'USGS 尚未提供 DYFI' : null;
    } catch (_) {
      if (_disposed || !_currentSelection(serial)) return;
      status = 'DYFI 加载失败，点击可重试';
    }
    if (!_disposed && _currentSelection(serial)) notifyListeners();
  }

  Future<UsgsDyfiFrame?> _request(QuakeMessage event) {
    // Share a transport only when both callers need the same revision.
    final key = _key(event);
    final pending = _requests[key];
    if (pending != null) return pending;
    final request = _fetch(event);
    _requests[key] = request;
    unawaited(
      request.then<void>(
        (_) => _requests.remove(key),
        onError: (Object error, StackTrace stack) {
          _requests.remove(key);
        },
      ),
    );
    return request;
  }

  List<UsgsDyfiCell> _projectCells(Map<String, dynamic> grid) {
    if (!_nativeCells) return UsgsDyfiCell.parse(grid);
    final rows = NativeDyfiGrid.projectCells(grid);
    final sourceFeatures = grid['features'] as List;
    return List.unmodifiable([
      for (var n = 0; n < rows.length; n++)
        UsgsDyfiCell(
          rings: List.unmodifiable([
            for (final ring in rows[n]['rings'] as List)
              List<LatLng>.unmodifiable([
                for (final point in ring as List)
                  LatLng(
                    (point[0] as num).toDouble(),
                    (point[1] as num).toDouble(),
                  ),
              ]),
          ]),
          cdi: (rows[n]['cdi'] as num).toDouble(),
          responses: rows[n]['responses'] as int,
          distance: (rows[n]['distance'] as num).toDouble(),
          // Preserve the Dart display representation, including unusual names
          // supplied as an ordered JSON object rather than a string.
          name: '${sourceFeatures[n]['properties']['name'] ?? ''}',
        ),
    ]);
  }

  Future<UsgsDyfiFrame?> _fetch(QuakeMessage event) async {
    final uri = event.usgsDetailUrl == null
        ? Uri.https('earthquake.usgs.gov', '/fdsnws/event/1/query', {
            'eventid': event.eventId,
            'format': 'geojson',
          })
        : Uri.parse(event.usgsDetailUrl!);
    final detail = await _json(uri);
    if (_disposed) return null;
    final p = detail['properties'];
    if (p is! Map ||
        (detail['id'] != event.eventId &&
            p['code'] != event.eventId &&
            p['ids']?.toString().split(',').contains(event.eventId) != true)) {
      throw const FormatException('USGS DYFI event identity');
    }
    var product = UsgsDyfiProduct.fromDetail(detail);
    final previous = _frames[event.eventId];
    if (product == null) return null;
    if (previous != null &&
        (product.identity == previous.product.identity ||
            !_notOlder(product.updated.microsecondsSinceEpoch,
                previous.product.updated.microsecondsSinceEpoch))) {
      return previous;
    }
    List<UsgsDyfiCell>? cells;
    if (product.gridUrl != null) {
      if (_nativeCells) {
        try {
          NativeDyfiGrid.requireCellsAbi();
          _nativeCellsAbiError = null;
        } on StateError catch (error) {
          _nativeCellsAbiError = error.message;
          rethrow;
        }
      }
      if (product.gridFormat == 'kmz') {
        final response = await _client
            .get(product.gridUrl!)
            .timeout(_timeout);
        if (!_ok(response.statusCode)) {
          throw StateError('USGS DYFI HTTP ${response.statusCode}');
        }
        final decoded = await NativeDyfiGrid.decodeKmz(response.bodyBytes);
        cells = _projectCells(
          Map<String, dynamic>.from(decoded['geojson'] as Map),
        );
        product = product.withGridResolution(decoded['gridKm'] as int?);
      } else {
        cells = _projectCells(await _json(product.gridUrl!));
      }
    }
    if (_disposed) return null;
    return UsgsDyfiFrame(
      event: _resolve(event),
      product: product,
      cells: cells,
    );
  }

  Future<Map<String, dynamic>> _json(Uri uri) async {
    final response = await _client
        .get(uri)
        .timeout(_timeout);
    if (!_ok(response.statusCode)) {
      throw StateError('USGS DYFI HTTP ${response.statusCode}');
    }
    final json = decodeApiJsonBytes(response.bodyBytes);
    if (json is! Map<String, dynamic>) {
      throw const FormatException('USGS DYFI JSON');
    }
    return json;
  }

  @override
  void dispose() {
    _disposed = true;
    ++_selectionSerial;
    _expiry.cancel();
    _client.close();
    super.dispose();
  }
}
