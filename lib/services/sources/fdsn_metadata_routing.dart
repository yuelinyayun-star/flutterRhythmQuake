import 'dart:convert';
import 'package:http/http.dart' as http;
import 'native_fdsn_station_api.dart';

/// Resolve the owning FDSN station service for EIDA networks forwarded by a
/// SeedLink relay. Cache per network, not per packet or component.
class FdsnMetadataRouting {
  final _networks = <String, Future<List<Uri>>>{};
  final _failedUntil = <String, DateTime>{};

  Future<List<Uri>> resolve(http.Client client, String network) {
    final until = _failedUntil[network];
    if (until != null &&
        (NativeFdsnStationApi.selected
            ? NativeFdsnStationApi.gate(
                8,
                DateTime.now().microsecondsSinceEpoch,
                until.microsecondsSinceEpoch,
              )
            : DateTime.now().isBefore(until))) {
      return Future.value(const []);
    }
    return _networks.putIfAbsent(network, () async {
      try {
        final response = await client
            .get(
              Uri.https(
                'geofon.gfz.de',
                '/eidaws/routing/1/query',
                NativeFdsnStationApi.selected
                    ? _nativeQuery(network)
                    : {
                        'service': 'station',
                        'network': network,
                        'format': 'get',
                      },
              ),
              headers: const {
                'User-Agent': 'FlutterRhythmQuake/1.0',
                'Accept': 'text/plain,*/*',
              },
            )
            .timeout(const Duration(seconds: 12));
        if (NativeFdsnStationApi.selected
            ? !NativeFdsnStationApi.gate(2, response.statusCode)
            : response.statusCode != 200) {
          _networks.remove(network);
          _failedUntil[network] = DateTime.now().add(
            const Duration(minutes: 1),
          );
          return const [];
        }
        if (NativeFdsnStationApi.selected) {
          return _nativeEndpoints(utf8.decode(response.bodyBytes));
        }
        final endpoints = <Uri>{};
        for (final line in const LineSplitter().convert(
          utf8.decode(response.bodyBytes),
        )) {
          final uri = Uri.tryParse(line.trim());
          if (uri == null ||
              !['https', 'http'].contains(uri.scheme) ||
              uri.host.isEmpty ||
              uri.userInfo.isNotEmpty ||
              !uri.path.endsWith('/fdsnws/station/1/query')) {
            continue;
          }
          endpoints.add(uri.replace(query: ''));
        }
        return endpoints.toList(growable: false);
      } catch (_) {
        _networks.remove(network);
        _failedUntil[network] = DateTime.now().add(const Duration(minutes: 1));
        return const [];
      }
    });
  }
}

Map<String, String> _nativeQuery(String network) {
  final rows = NativeFdsnStationApi.transform(8, jsonEncode([network]));
  return {
    for (final row in rows)
      (row as List<dynamic>)[0] as String: row[1] as String,
  };
}

List<Uri> _nativeEndpoints(String text) {
  final candidates = <Uri>[];
  for (final line in const LineSplitter().convert(text)) {
    final uri = Uri.tryParse(line.trim());
    if (uri != null) candidates.add(uri);
  }
  final stripped = [for (final uri in candidates) uri.replace(query: '')];
  final selected = NativeFdsnStationApi.transform(
    9,
    jsonEncode([
      for (var i = 0; i < candidates.length; i++)
        [
          candidates[i].scheme,
          candidates[i].host,
          candidates[i].userInfo,
          candidates[i].path,
          stripped[i].toString(),
        ],
    ]),
  );
  return selected.map((i) => stripped[i as int]).toList(growable: false);
}
