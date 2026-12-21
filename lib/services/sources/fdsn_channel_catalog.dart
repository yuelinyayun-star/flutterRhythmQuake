import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'fdsn_channel_sensitivity.dart';
import 'fdsn_metadata_routing.dart';
import 'fdsn_source_catalog.dart';
import 'native_fdsn_station_api.dart';

/// GQ's channel-database approach: load metadata by network, not by packet.
/// The dictionary is indexed by exact NSLC and retains every returned epoch.
class FdsnChannelCatalog {
  FdsnChannelCatalog(this.client);
  final http.Client client;
  final _routing = FdsnMetadataRouting();
  final _networks =
      <String, Future<Map<String, List<FdsnChannelSensitivity>>>>{};
  final _retryAfter = <String, DateTime>{};
  Map<String, Set<String>>? _selectedStations;
  bool _closed = false;
  int _active = 0;
  final _waiting = <Completer<void>>[];

  void selectStations(Iterable<(String, String, String)> stations) {
    final next = <String, Set<String>>{};
    for (final (source, network, station) in stations) {
      (next['$source:$network'] ??= {}).add(station);
    }
    for (final key in _networks.keys.toList()) {
      if (NativeFdsnStationApi.selected
          ? _channelDecision(7, [
              _selectedStations?[key]?.toList(),
              next[key]?.toList(),
            ])
          : !setEquals(_selectedStations?[key], next[key])) {
        _networks.remove(key);
        _retryAfter.remove(key);
      }
    }
    _selectedStations = next;
  }

  Future<Map<String, List<FdsnChannelSensitivity>>> load(
    String source,
    String network,
  ) {
    final key = '$source:$network';
    if (NativeFdsnStationApi.selected
        ? !NativeFdsnStationApi.gate(
            4,
            _selectedStations == null ? 0 : 1,
            _selectedStations?.containsKey(key) == true ? 1 : 0,
          )
        : _selectedStations != null && !_selectedStations!.containsKey(key)) {
      return Future.value(const {});
    }
    final retry = _retryAfter[key];
    if (NativeFdsnStationApi.selected
        ? retry != null &&
              NativeFdsnStationApi.gate(
                5,
                1,
                DateTime.now().microsecondsSinceEpoch,
                retry.microsecondsSinceEpoch,
              )
        : retry != null && !DateTime.now().isBefore(retry)) {
      _networks.remove(key);
      _retryAfter.remove(key);
    }
    return _networks.putIfAbsent(
      key,
      () => _load(source, network).then((result) {
        if (NativeFdsnStationApi.selected
            ? NativeFdsnStationApi.gate(6, result.length)
            : result.isEmpty) {
          _retryAfter[key] = DateTime.now().add(const Duration(minutes: 1));
        }
        return result;
      }),
    );
  }

  Future<FdsnChannelSensitivity?> find({
    required String source,
    required String network,
    required String station,
    required String location,
    required String channel,
    required DateTime time,
  }) async {
    final channels = await load(source, network);
    final epochs =
        channels['$network.$station.$location.$channel'] ??
        const <FdsnChannelSensitivity>[];
    if (NativeFdsnStationApi.selected) {
      final index =
          NativeFdsnStationApi.transform(
                4,
                jsonEncode([
                  [
                    for (final epoch in epochs)
                      [
                        epoch.start.microsecondsSinceEpoch,
                        epoch.end?.microsecondsSinceEpoch,
                      ],
                  ],
                  time.microsecondsSinceEpoch,
                ]),
              ).single
              as int?;
      return index == null ? null : epochs[index];
    }
    FdsnChannelSensitivity? best;
    for (final epoch in epochs) {
      if (epoch.covers(time) &&
          (best == null || epoch.start.isAfter(best.start))) {
        best = epoch;
      }
    }
    return best;
  }

  Future<Map<String, List<FdsnChannelSensitivity>>> _load(
    String source,
    String network,
  ) async {
    if (_closed) return {};
    final selected = _selectedStations?['$source:$network'];
    if (NativeFdsnStationApi.selected
        ? !NativeFdsnStationApi.gate(7, _active)
        : _active >= 4) {
      final ready = Completer<void>();
      _waiting.add(ready);
      await ready.future;
    } else {
      _active++;
    }
    if (_closed) return {};
    try {
      final config = FdsnSourceCatalog.find(source);
      if (config == null) return {};
      final base = Uri.parse(config.stationUrl);
      final result = <String, List<FdsnChannelSensitivity>>{};
      Future<void> fetch(Uri endpoint) async {
        try {
          final response = await client
              .get(
                endpoint.replace(
                  queryParameters: NativeFdsnStationApi.selected
                      ? _channelQuery(network)
                      : {
                          'network': network,
                          'channel': 'HN?,HL?,HH?,BH?,EH?,SH?',
                          'level': 'channel',
                          'format': 'text',
                          'nodata': '204',
                          'endafter': DateTime.now()
                              .toUtc()
                              .subtract(const Duration(minutes: 3))
                              .toIso8601String(),
                        },
                ),
                headers: const {
                  'Accept': 'text/plain',
                  'User-Agent': 'FlutterRhythmQuake/1.0',
                },
              )
              .timeout(const Duration(seconds: 60));
          if (_closed ||
              (NativeFdsnStationApi.selected
                  ? !NativeFdsnStationApi.gate(2, response.statusCode)
                  : response.statusCode != 200))
            return;
          final parsed = await compute(
            NativeFdsnStationApi.selected
                ? _parseNativeChannels
                : _parseSelectedChannels,
            (utf8.decode(response.bodyBytes), network, selected),
          );
          if (_closed) return;
          for (final entry in parsed.entries) {
            result.putIfAbsent(entry.key, () => []).addAll(entry.value);
          }
        } catch (error) {
          if (!_closed) {
            debugPrint('FDSN channel catalogue $source/$network: $error');
          }
        }
      }

      await fetch(base);
      if (!_closed && config.routeMetadata) {
        for (final route in await _routing.resolve(client, network)) {
          if (_closed) return {};
          if (NativeFdsnStationApi.selected
              ? !_channelDecision(6, [route.host, base.host])
              : route.host == base.host ||
                    (route.host == 'geofon.gfz.de' &&
                        base.host == 'geofon.gfz-potsdam.de')) {
            continue;
          }
          await fetch(route);
        }
      }
      if (!_closed) {
        debugPrint(
          'FDSN channel catalogue $source/$network: ${result.length} channels',
        );
      }
      return result;
    } finally {
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete();
      } else {
        _active--;
      }
    }
  }

  void dispose() {
    _closed = true;
    client.close();
    for (final ready in _waiting) {
      ready.complete();
    }
    _waiting.clear();
    _networks.clear();
    _retryAfter.clear();
  }
}

Map<String, List<FdsnChannelSensitivity>> parseFdsnChannelCatalog(
  (String, String) input, {
  Set<String>? stations,
}) {
  final result = <String, List<FdsnChannelSensitivity>>{};
  for (final line in const LineSplitter().convert(input.$1)) {
    if (line.startsWith('#') || line.isEmpty) continue;
    final c = line.split('|').map((v) => v.trim()).toList(growable: false);
    if (c.length < 17 || c[0] != input.$2) continue;
    if (stations != null && !stations.contains(c[1])) continue;
    final start = DateTime.tryParse(c[15].endsWith('Z') ? c[15] : '${c[15]}Z');
    if (start == null) continue;
    final response = FdsnChannelSensitivity.parse(
      line,
      network: c[0],
      station: c[1],
      location: c[2],
      channel: c[3],
      time: start,
    );
    if (response != null) {
      result
          .putIfAbsent('${c[0]}.${c[1]}.${c[2]}.${c[3]}', () => [])
          .add(response);
    }
  }
  return result;
}

Map<String, List<FdsnChannelSensitivity>> _parseSelectedChannels(
  (String, String, Set<String>?) input,
) => parseFdsnChannelCatalog((input.$1, input.$2), stations: input.$3);

bool _channelDecision(int mode, List<Object?> args) =>
    NativeFdsnStationApi.transform(mode, jsonEncode(args)).single as bool;

Map<String, String> _channelQuery(String network) {
  final rows = NativeFdsnStationApi.transform(
    5,
    jsonEncode([
      network,
      DateTime.now()
          .toUtc()
          .subtract(const Duration(minutes: 3))
          .toIso8601String(),
    ]),
  );
  return {
    for (final row in rows)
      (row as List<dynamic>)[0] as String: row[1] as String,
  };
}

Map<String, List<FdsnChannelSensitivity>> _parseNativeChannels(
  (String, String, Set<String>?) input,
) {
  final rows = NativeFdsnStationApi.transform(
    3,
    jsonEncode([input.$1, input.$2, input.$3?.toList()]),
  );
  final result = <String, List<FdsnChannelSensitivity>>{};
  DateTime date(int time) =>
      DateTime.fromMicrosecondsSinceEpoch(time, isUtc: true);
  double? number(dynamic value) =>
      value == null ? null : double.parse(value as String);
  for (final raw in rows) {
    final row = raw as List<dynamic>;
    result
        .putIfAbsent(row[0] as String, () => [])
        .add(
          FdsnChannelSensitivity(
            double.parse(row[1] as String),
            row[2] as String,
            date(row[3] as int),
            row[4] == null ? null : date(row[4] as int),
            latitude: number(row[5]),
            longitude: number(row[6]),
            elevation: number(row[7]),
          ),
        );
  }
  return result;
}
