import 'dart:typed_data';

import 'nied_display_detection_frame.dart';
import 'nied_display_frame.dart';

/// Atomic mailbox envelope. The two slices must represent the same frame.
class NiedShadowEnvelope {
  static const _magic = 0x48535152; // RQSH
  static const _header = 16;
  static const _maxBytes = 4 * 1024 * 1024;

  static Uint8List? encode(
    Uint8List station,
    Uint8List detection, {
    int controlSequence = 0,
  }) {
    final size = _header + station.length + detection.length;
    if (station.isEmpty || detection.isEmpty || size > _maxBytes) return null;
    final bytes = Uint8List(size);
    ByteData.sublistView(bytes)
      ..setUint32(0, _magic, Endian.little)
      ..setUint32(4, station.length, Endian.little)
      ..setUint32(8, detection.length, Endian.little)
      ..setUint32(12, controlSequence, Endian.little);
    bytes.setRange(_header, _header + station.length, station);
    bytes.setRange(_header + station.length, size, detection);
    return bytes;
  }

  static (int, NiedDisplayFrame, NiedDisplayDetectionFrame)? decode(
    Uint8List bytes,
  ) {
    if (bytes.length < _header || bytes.length > _maxBytes) return null;
    final data = ByteData.sublistView(bytes);
    if (data.getUint32(0, Endian.little) != _magic) return null;
    final stationEnd = _header + data.getUint32(4, Endian.little);
    final end = stationEnd + data.getUint32(8, Endian.little);
    if (end != bytes.length || stationEnd == _header || stationEnd == end) {
      return null;
    }
    final station = NiedDisplayFrame.decode(
      Uint8List.sublistView(bytes, _header, stationEnd),
    );
    final detection = NiedDisplayDetectionFrame.decode(
      Uint8List.sublistView(bytes, stationEnd, end),
    );
    if (station == null ||
        detection == null ||
        !detection.matchesStationFrame(station)) {
      return null;
    }
    return (data.getUint32(12, Endian.little), station, detection);
  }
}
