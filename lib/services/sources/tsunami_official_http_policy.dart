import 'package:flutter/foundation.dart';
import '../native_jma_tsunami.dart';

abstract final class TsunamiOfficialHttpPolicy {
  static bool get selected =>
      const bool.fromEnvironment('RQ_TSUNAMI_OFFICIAL_HTTP_RUST_CANDIDATE') &&
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows &&
      NativeJmaTsunami.supported;

  static bool _decision(String op, Map<String, Object?> facts) {
    try {
      return NativeJmaTsunami.prepare({'op': op, ...facts})['allowed'] == true;
    } on FormatException {
      return false;
    } on StateError {
      return false;
    } on ArgumentError {
      return false;
    }
  }

  static bool allows(String kind, Uri uri, {
    String source = '', String event = '', String report = '',
  }) => _decision('officialHttpRoute', {
    'kind': kind, 'host': uri.host, 'path': uri.path,
    'segments': uri.pathSegments, 'hasUserInfo': uri.userInfo.isNotEmpty,
    'source': source, 'event': event, 'report': report,
  });

  static bool get available => _decision('officialHttpAvailable', const {});

  static bool statusAccepted(int code) => selected
      ? _decision('officialHttpStatus', {'status': code}) : code == 200;

  static bool noaaBulletinAccepted(String body) =>
      _decision('officialHttpNoaaBulletin', {'body': body});
}
