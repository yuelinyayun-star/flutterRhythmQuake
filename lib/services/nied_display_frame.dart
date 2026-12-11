import 'dart:typed_data';

import 'sources/nied_monitor.dart';

/// Version 1 live-map presentation payload. It carries raw KA level/missing
/// flags only. Rendering zoom, information focus, badge settings, detection,
/// and record/replay ownership must not be encoded into this display view.
class NiedDisplayFrame {
  NiedDisplayFrame._(this._bytes, this._data);

  static const _magic = 0x444e5152; // RQND in little-endian byte order.
  static const _headerBytes = 32;
  static const _rowBytes = 8;
  static const _maxStations = 20000;
  static const _uint32Max = 0xffffffff;

  final Uint8List _bytes;
  final ByteData _data;
  int get count => _data.getUint32(4, Endian.little);
  int get generation => _data.getUint32(8, Endian.little);
  int get catalogueSignature => _data.getUint32(12, Endian.little);
  int get frameStampMicros => _data.getInt64(16, Endian.little);
  bool get replay => _data.getUint32(24, Endian.little) != 0;

  int stationIdAt(int index) =>
      _data.getUint32(_rowOffset(index), Endian.little);
  int levelAt(int index) => _data.getInt8(_rowOffset(index) + 4);
  bool missingAt(int index) => _bytes[_rowOffset(index) + 5] != 0;
  bool isActiveAt(int index) => _bytes[_rowOffset(index) + 6] != 0;

  int _rowOffset(int index) {
    RangeError.checkValueInInterval(index, 0, count - 1, 'index');
    return _headerBytes + index * _rowBytes;
  }

  static bool _validId(int id) => id >= 0 && id <= _uint32Max;
  static bool _validLevel(int level) => level >= -1 && level <= 20;

  /// Hash exact latitude/longitude and upstream ID in original paint order.
  /// A matching signature alone is not a lifecycle guarantee; the consumer
  /// must also check producer generation/frame and exact ordered station IDs.
  static int? signatureOf(List<NiedStation> stations) {
    if (stations.isEmpty || stations.length > _maxStations) return null;
    final ids = <int>{};
    final record = ByteData(20);
    final bytes = record.buffer.asUint8List();
    var hash = 0x811c9dc5;
    for (final station in stations) {
      final coord = station.coordinate;
      if (!_validId(station.id) ||
          !ids.add(station.id) ||
          !coord.latitude.isFinite ||
          !coord.longitude.isFinite) {
        return null;
      }
      record.setUint32(0, station.id, Endian.little);
      record.setFloat64(4, coord.latitude, Endian.little);
      record.setFloat64(12, coord.longitude, Endian.little);
      for (final byte in bytes) {
        hash = ((hash ^ byte) * 0x01000193) & _uint32Max;
      }
    }
    return hash;
  }

  static Uint8List? encodeStations(
    List<NiedStation> stations, {
    required int generation,
    required int frameStampMicros,
    bool replay = false,
  }) {
    final signature = signatureOf(stations);
    if (signature == null ||
        generation <= 0 ||
        generation > _uint32Max ||
        frameStampMicros <= 0) {
      return null;
    }
    final bytes = Uint8List(_headerBytes + stations.length * _rowBytes);
    final data = ByteData.sublistView(bytes)
      ..setUint32(0, _magic, Endian.little)
      ..setUint32(4, stations.length, Endian.little)
      ..setUint32(8, generation, Endian.little)
      ..setUint32(12, signature, Endian.little)
      ..setInt64(16, frameStampMicros, Endian.little)
      ..setUint32(24, replay ? 1 : 0, Endian.little);
    for (var i = 0; i < stations.length; i++) {
      final station = stations[i];
      if (!_validLevel(station.level)) return null;
      final offset = _headerBytes + i * _rowBytes;
      data.setUint32(offset, station.id, Endian.little);
      data.setInt8(offset + 4, station.level);
      data.setUint8(offset + 5, station.isRealtimeObservationMissing ? 1 : 0);
      data.setUint8(offset + 6, station.isActive ? 1 : 0);
    }
    return bytes.asUnmodifiableView();
  }

  /// Input belongs to the immutable latest-slot bridge for the view lifetime.
  static NiedDisplayFrame? decode(Uint8List bytes) {
    if (bytes.length < _headerBytes) return null;
    final immutable = bytes.asUnmodifiableView();
    final data = ByteData.sublistView(immutable);
    final count = data.getUint32(4, Endian.little);
    if (data.getUint32(0, Endian.little) != _magic ||
        count == 0 ||
        count > _maxStations ||
        bytes.length != _headerBytes + count * _rowBytes ||
        data.getUint32(8, Endian.little) == 0 ||
        data.getInt64(16, Endian.little) <= 0 ||
        data.getUint32(24, Endian.little) > 1 ||
        data.getUint32(28, Endian.little) != 0) {
      return null;
    }
    final ids = <int>{};
    for (var i = 0; i < count; i++) {
      final offset = _headerBytes + i * _rowBytes;
      if (!ids.add(data.getUint32(offset, Endian.little)) ||
          !_validLevel(data.getInt8(offset + 4)) ||
          data.getUint8(offset + 5) > 1 ||
          data.getUint8(offset + 6) > 1 ||
          data.getUint8(offset + 7) != 0) {
        return null;
      }
    }
    return NiedDisplayFrame._(immutable, data);
  }

  bool matchesOrderedIds(List<NiedStation> stations) {
    if (stations.length != count) return false;
    for (var i = 0; i < count; i++) {
      if (stations[i].id != stationIdAt(i)) return false;
    }
    return true;
  }
}
