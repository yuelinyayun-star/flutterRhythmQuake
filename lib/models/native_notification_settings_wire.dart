import 'dart:typed_data';

/// Lossless raw SharedPreferences transport for the native settings owner.
/// Keep persisted integer/double types distinct and retain all f64 bits.
/// This is only serialization; rules, defaults and writes live in Rust.
abstract final class NativeNotificationSettingsWire {
  static Object raw(Object value) => value is double ? rawDouble(value) : value;

  static Map<String, String> rawDouble(double value) {
    final bytes = ByteData(8)..setFloat64(0, value, Endian.little);
    final signed = bytes.getUint64(0, Endian.little);
    // On Dart VM a high sign bit can appear as a signed int. Rust's wire
    // expects the unsigned bit pattern even for negative infinity/NaNs.
    return {
      '\u0024rqF64': BigInt.from(signed).toUnsigned(64).toRadixString(16),
    };
  }

  static Object displayDouble(double value) =>
      value.isFinite ? value : rawDouble(value);
}
