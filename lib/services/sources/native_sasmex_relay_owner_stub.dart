import 'package:web_socket_channel/web_socket_channel.dart';

import '../../models/source_status.dart';

final class NativeSasmexRelayOwner {
  NativeSasmexRelayOwner({
    required String url,
    required Future<void> Function() prepare,
    required void Function(SourceStatus) onStatus,
    required void Function(Object?) onMessage,
    WebSocketChannel Function(Uri)? socketFactory,
  });
  static bool get enabled => false;
  void connect() {}
  void disconnect() {}
  void dispose() {}
}
