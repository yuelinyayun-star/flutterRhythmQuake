import 'dart:typed_data';

Future<int> getNtpOffset({
  required String lookUpAddress,
  required Duration timeout,
  int port = 123,
}) => Future.error(UnsupportedError('UDP NTP is unavailable in browsers'));

Future<int> getNativeNtpOffset({
  required String lookUpAddress,
  required Duration timeout,
  required DateTime Function() wallClock,
  required Uint8List Function(int, int) encode,
  required int Function(Uint8List, int) decode,
  int port = 123,
}) => Future.error(UnsupportedError('UDP NTP is unavailable in browsers'));
