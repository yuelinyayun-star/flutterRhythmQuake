import '../models/unified_quake_data.dart';

typedef FormalLiveRender = void Function(
  List<UnifiedQuakeData>,
  Map<String, dynamic>,
  Map<int, UnifiedQuakeData>,
);
typedef FormalLiveActionSink = void Function(
  Object,
  List<Object?>,
  Map<int, UnifiedQuakeData>,
  int,
);

abstract final class FormalWebLiveOwner {
  static Never _missing() =>
      throw UnsupportedError('Web live candidate unavailable');
  static FormalWebLiveOwner open({
    required FormalLiveRender render,
    required FormalLiveActionSink action,
    required void Function(Object, StackTrace) problem,
    int Function()? clockUs,
  }) => _missing();
  bool get isReady => false;
  void restore({
    required List<List<UnifiedQuakeData>> history,
    required int restoredCount,
    required List<int> firstArrivedUs,
    required List<String> eventIds,
    required Map<String, Object?> context,
    Map<String, List<String>> rows = const {},
  }) => _missing();
  void submitAuthorized(
    UnifiedQuakeData report,
    Map<String, Object?> context, {
    bool alreadyAccepted = false,
    bool suppressEffects = false,
    bool directLpgm = false,
  }) => _missing();
  void dismiss(String key, Map<String, Object?> context) => _missing();
  void clearLpgm(String key, Map<String, Object?> context) => _missing();
  void speechState(bool busy, Map<String, Object?> context) => _missing();
  void replaceProduct(
    String source,
    UnifiedQuakeData? event,
    Map<String, Object?> context, {
    required int requestId,
  }) => _missing();
  void presentReplay(UnifiedQuakeData event, Map<String, Object?> context) =>
      _missing();
  void expireReplay(UnifiedQuakeData event, Map<String, Object?> context) =>
      _missing();
  void clearReplay(String session, Map<String, Object?> context) => _missing();
  void pulse() => _missing();
  Map<String, dynamic> exportState() => _missing();
  void close() => _missing();
}
