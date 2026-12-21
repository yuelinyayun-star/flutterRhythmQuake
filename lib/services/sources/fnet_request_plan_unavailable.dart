/// The selected Rust F-net request plan cannot start on the loaded native ABI.
/// Host coordinators may isolate this source without reverting to Dart.
final class FnetRequestPlanUnavailable extends StateError {
  FnetRequestPlanUnavailable(String detail)
    : super('Required native F-net CMT request plan unavailable: $detail');
}
