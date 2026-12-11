import 'package:http/http.dart' as http;

http.Client createTsunamiRegionClient({
  Duration timeout = const Duration(seconds: 10),
}) => http.Client();
