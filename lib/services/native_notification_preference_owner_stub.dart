final class NativeNotificationPreferenceOwner {
  static bool get androidHost => false;
  static NativeNotificationPreferenceOwner? open({bool windowsOnly = true}) =>
      null;
  Map<String, dynamic> apply(Map<String, dynamic> message) =>
      throw UnsupportedError('notification preferences unavailable');
  void dispose() {}
}
