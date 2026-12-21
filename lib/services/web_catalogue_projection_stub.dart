import '../models/quake_message.dart';

abstract final class WebCatalogueProjection {
  static const enabled = false;
  static bool ready() => false;
  static T? attempt<T extends Object>(String operation, T Function() call) =>
      null;
  static List<QuakeMessage> flat(
    Map<String, List<QuakeMessage>> buckets,
    Set<String> sources,
    double magnitude,
    double? Function(String) threshold,
  ) => throw UnsupportedError('Web catalogue');
  static bool sameJma(QuakeMessage a, QuakeMessage b) =>
      throw UnsupportedError('Web catalogue');
  static List<int?> observed(
    List<QuakeMessage> summaries,
    List<QuakeMessage> reports,
  ) => throw UnsupportedError('Web catalogue');
  static List<QuakeMessage> sortBucket(List<QuakeMessage> rows) =>
      throw UnsupportedError('Web catalogue');

  static ({
    List<QuakeMessage>? pruned,
    List<QuakeMessage>? updated,
    Map<String, String> aliases,
  })
  upsert(
    String bucket,
    List<QuakeMessage> rows,
    QuakeMessage incoming,
    bool replay,
    Map<String, String>? aliases,
    bool unified,
    QuakeSourceType? agency,
  ) => throw UnsupportedError('Web catalogue');
}
