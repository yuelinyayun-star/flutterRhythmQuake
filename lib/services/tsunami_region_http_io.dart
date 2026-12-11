import 'package:http/http.dart' as http;

import 'sources/native_http_client.dart';

http.Client createTsunamiRegionClient({
  Duration timeout = const Duration(seconds: 10),
}) =>
    NativeHttpClient(requestTimeout: timeout);
