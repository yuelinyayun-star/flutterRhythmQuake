import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ntp/ntp.dart';

Future<int> getNtpOffset({
  required String lookUpAddress,
  required Duration timeout,
  int port = 123,
}) => NTP.getNtpOffset(
  lookUpAddress: lookUpAddress,
  timeout: timeout,
  port: port,
);

Future<int> getNativeNtpOffset({
  required String lookUpAddress,
  required Duration timeout,
  required DateTime Function() wallClock,
  required Uint8List Function(int, int) encode,
  required int Function(Uint8List, int) decode,
  int port = 123,
}) async {
  final addresses = await InternetAddress.lookup(lookUpAddress);
  if (addresses.isEmpty) {
    return Future<int>.error('Could not resolve address for $lookUpAddress.');
  }
  final server = addresses.first;
  final local = server.type == InternetAddressType.IPv6
      ? InternetAddress.anyIPv6
      : InternetAddress.anyIPv4;
  final socket = await RawDatagramSocket.bind(local, 0);
  Datagram? reply;
  try {
    socket.send(
      encode(wallClock().millisecondsSinceEpoch, Random().nextInt(255)),
      server,
      port,
    );
    await socket.timeout(timeout).firstWhere((event) {
      if (event == RawSocketEvent.read) reply = socket.receive();
      return reply != null;
    });
  } finally {
    socket.close();
  }
  final received = reply;
  if (received == null) return Future<int>.error('Received empty response.');
  return decode(received.data, wallClock().millisecondsSinceEpoch);
}
