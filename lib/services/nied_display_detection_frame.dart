import 'dart:convert';
import 'dart:typed_data';

import 'nied_display_frame.dart';
import 'sources/shake_detection_service.dart';

/// RQDG v1: a bounded little-endian display sidecar. The header identifies the
/// exact RQND parent frame; consumers must reject non-matching metadata.
final class NiedDisplayDetectionFrame {
  NiedDisplayDetectionFrame._(this._bytes, this._data);

  static const _magic = 0x47445152;
  static const _header = 88;
  static const _stationRow = 32;
  static const _areaRow = 12;
  static const _gridRow = 36;
  static const _maxStation = 20000;
  static const _maxArea = 4096;
  static const _maxGrid = 20000;
  static const _maxBytes = 4 * 1024 * 1024;
  static const _maxText = 1 << 16;
  static const _le = Endian.little;

  final Uint8List _bytes;
  final ByteData _data;

  int get generation => _u32(8);
  int get catalogueSignature => _u32(12);
  int get frameStampMicros => _data.getInt64(16, _le);
  bool get replay => _bytes[24] != 0;
  ShakeDetectStage get stage => ShakeDetectStage.values[_bytes[25]];
  int get weakCount => _u32(28);
  int get detectedCount => _u32(32);
  int get strongCount => _u32(36);
  int get maxShindo => _i32(40);
  int get stationCount => _u32(44);
  int get areaCount => _u32(48);
  int get gridCount => _u32(52);
  double? get hypoLat => _hypo(0);
  double? get hypoLng => _hypo(1);
  double? get hypoDepth => _hypo(2);
  double? get hypoConfidence => _hypo(3);

  int get _areaStart => _header + stationCount * _stationRow;
  int get _gridStart => _areaStart + areaCount * _areaRow;
  int get _stringsStart => _gridStart + gridCount * _gridRow;
  int _u32(int offset) => _data.getUint32(offset, _le);
  int _i32(int offset) => _data.getInt32(offset, _le);
  double _f64(int offset) => _data.getFloat64(offset, _le);
  double? _hypo(int i) => _bytes[26] & (1 << i) == 0 ? null : _f64(56 + i * 8);

  bool matchesStationFrame(NiedDisplayFrame frame) =>
      generation == frame.generation &&
      catalogueSignature == frame.catalogueSignature &&
      frameStampMicros == frame.frameStampMicros &&
      replay == frame.replay;

  int _row(int i, int max, int start, int stride) =>
      start + RangeError.checkValidIndex(i, this, 'index', max) * stride;
  int _station(int i) => _row(i, stationCount, _header, _stationRow);
  int _area(int i) => _row(i, areaCount, _areaStart, _areaRow);
  int _grid(int i) => _row(i, gridCount, _gridStart, _gridRow);

  int stationLevelAt(int i) => _i32(_station(i));
  int stationJmaShindoAt(int i) => _i32(_station(i) + 4);
  int stationDetectStateAt(int i) => _i32(_station(i) + 8);
  String stationCodeAt(int i) => _string(_station(i) + 12);
  String stationPrefectureAt(int i) => _string(_station(i) + 18);
  String stationDetectReasonAt(int i) => _string(_station(i) + 24);

  int areaIdAt(int i) => _u32(_area(i));
  double areaShindoAt(int i) => _f64(_area(i) + 4);

  String gridKeyAt(int i) => _string(_grid(i) + 28);
  double gridLatitudeAt(int i) => _f64(_grid(i));
  double gridLongitudeAt(int i) => _f64(_grid(i) + 8);
  double gridShindoAt(int i) => _f64(_grid(i) + 16);
  int gridLevelAt(int i) => _i32(_grid(i) + 24);

  String _string(int ref) {
    final start = _stringsStart + _u32(ref);
    final size = _data.getUint16(ref + 4, _le);
    return utf8.decode(Uint8List.sublistView(_bytes, start, start + size));
  }

  static bool _uint32(int value) => value >= 0 && value <= 0xffffffff;
  static bool _int32(int value) => value >= -0x80000000 && value <= 0x7fffffff;

  static Uint8List? encode(
    ShakeDetectionSnapshot snapshot, {
    required int generation,
    required int catalogueSignature,
    required int frameStampMicros,
    bool replay = false,
  }) {
    if (generation <= 0 ||
        !_uint32(generation) ||
        !_uint32(catalogueSignature) ||
        frameStampMicros <= 0 ||
        !_uint32(snapshot.weakCount) ||
        !_uint32(snapshot.detectedCount) ||
        !_uint32(snapshot.strongCount) ||
        !_int32(snapshot.maxShindo) ||
        snapshot.detectedStations.length > _maxStation ||
        snapshot.subAreaShindo.length > _maxArea ||
        snapshot.gridCells.length > _maxGrid) {
      return null;
    }
    final tableSize =
        _header +
        snapshot.detectedStations.length * _stationRow +
        snapshot.subAreaShindo.length * _areaRow +
        snapshot.gridCells.length * _gridRow;
    final table = ByteData(tableSize);
    final strings = BytesBuilder(copy: false);
    final indices = <String, (int, int)>{};
    bool putString(int pos, String value) {
      if (value.length >= _maxText) return false;
      final existing = indices[value];
      final bytes = existing == null ? utf8.encode(value) : null;
      final length = existing?.$2 ?? bytes!.length;
      final start = existing?.$1 ?? strings.length;
      if (length >= _maxText ||
          (bytes != null && tableSize + strings.length + length > _maxBytes)) {
        return false;
      }
      if (bytes != null) {
        strings.add(bytes);
        indices[value] = (start, length);
      }

      table.setUint32(pos, start, _le);
      table.setUint16(pos + 4, length, _le);
      return true;
    }

    var mask = 0;
    final hypo = [
      snapshot.hypoLat,
      snapshot.hypoLng,
      snapshot.hypoDepth,
      snapshot.hypoConfidence,
    ];
    for (var i = 0; i < hypo.length; i++) {
      final value = hypo[i];
      if (value == null) continue;
      if (!value.isFinite) return null;
      mask |= 1 << i;
      table.setFloat64(56 + i * 8, value, _le);
    }
    table
      ..setUint32(0, _magic, _le)
      ..setUint32(4, 1, _le)
      ..setUint32(8, generation, _le)
      ..setUint32(12, catalogueSignature, _le)
      ..setInt64(16, frameStampMicros, _le)
      ..setUint8(24, replay ? 1 : 0)
      ..setUint8(25, snapshot.stage.index)
      ..setUint8(26, mask)
      ..setUint32(28, snapshot.weakCount, _le)
      ..setUint32(32, snapshot.detectedCount, _le)
      ..setUint32(36, snapshot.strongCount, _le)
      ..setInt32(40, snapshot.maxShindo, _le)
      ..setUint32(44, snapshot.detectedStations.length, _le)
      ..setUint32(48, snapshot.subAreaShindo.length, _le)
      ..setUint32(52, snapshot.gridCells.length, _le);
    var at = _header;
    for (final entry in snapshot.detectedStations) {
      if (!_int32(entry.level) ||
          !_int32(entry.jmaShindo) ||
          !_int32(entry.detectState) ||
          !putString(at + 12, entry.code) ||
          !putString(at + 18, entry.prefecture) ||
          !putString(at + 24, entry.detectReason))
        return null;
      table
        ..setInt32(at, entry.level, _le)
        ..setInt32(at + 4, entry.jmaShindo, _le)
        ..setInt32(at + 8, entry.detectState, _le);
      at += _stationRow;
    }
    for (final entry in snapshot.subAreaShindo.entries) {
      if (entry.key == 0 || !_uint32(entry.key) || !entry.value.isFinite)
        return null;
      table
        ..setUint32(at, entry.key, _le)
        ..setFloat64(at + 4, entry.value, _le);
      at += _areaRow;
    }
    for (final entry in snapshot.gridCells.entries) {
      final value = entry.value;
      if (!value.center.latitude.isFinite ||
          !value.center.longitude.isFinite ||
          !value.shindo.isFinite ||
          !_int32(value.level) ||
          !putString(at + 28, entry.key))
        return null;
      table
        ..setFloat64(at, value.center.latitude, _le)
        ..setFloat64(at + 8, value.center.longitude, _le)
        ..setFloat64(at + 16, value.shindo, _le)
        ..setInt32(at + 24, value.level, _le);
      at += _gridRow;
    }
    return (BytesBuilder(copy: false)
          ..add(table.buffer.asUint8List())
          ..add(strings.takeBytes()))
        .takeBytes()
        .asUnmodifiableView();
  }

  /// The mailbox owns the immutable payload; indexed access does not rebuild
  /// ShakeDetectionSnapshot, stations, LatLng, or lists of grid objects.
  static NiedDisplayDetectionFrame? decode(Uint8List bytes) {
    if (bytes.length < _header || bytes.length > _maxBytes) return null;
    final immutable = bytes.asUnmodifiableView();
    final frame = NiedDisplayDetectionFrame._(
      immutable,
      ByteData.sublistView(immutable),
    );
    if (frame._u32(0) != _magic ||
        frame._u32(4) != 1 ||
        frame.generation == 0 ||
        frame.frameStampMicros <= 0 ||
        bytes[24] > 1 ||
        bytes[25] >= ShakeDetectStage.values.length ||
        bytes[26] > 15 ||
        bytes[27] != 0 ||
        frame.stationCount > _maxStation ||
        frame.areaCount > _maxArea ||
        frame.gridCount > _maxGrid ||
        frame._stringsStart > bytes.length)
      return null;
    for (var i = 0; i < 4; i++) {
      final raw = frame._f64(56 + i * 8);
      if (!raw.isFinite || (frame._hypo(i) == null && raw != 0)) return null;
    }
    bool validString(int ref) {
      final start = frame._u32(ref);
      final length = frame._data.getUint16(ref + 4, _le);
      return start + length <= bytes.length - frame._stringsStart;
    }

    for (var i = 0; i < frame.stationCount; i++) {
      final at = frame._station(i);
      if (!validString(at + 12) ||
          !validString(at + 18) ||
          !validString(at + 24) ||
          frame._data.getUint16(at + 30, _le) != 0)
        return null;
    }
    for (var i = 0; i < frame.areaCount; i++) {
      if (frame.areaIdAt(i) == 0 || !frame.areaShindoAt(i).isFinite)
        return null;
    }
    for (var i = 0; i < frame.gridCount; i++) {
      if (!validString(frame._grid(i) + 28) ||
          frame._data.getUint16(frame._grid(i) + 34, _le) != 0 ||
          !frame.gridLatitudeAt(i).isFinite ||
          !frame.gridLongitudeAt(i).isFinite ||
          !frame.gridShindoAt(i).isFinite)
        return null;
    }
    return frame;
  }
}
