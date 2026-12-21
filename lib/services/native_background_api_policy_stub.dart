int selectNativeBackgroundApis(List<int> rows) =>
    throw UnsupportedError('Background API selection requires station core.');

bool get nativeBackgroundReloadSupported => false;
int nativeBackgroundReloadMask(
  Map<String, Object> before,
  Map<String, Object> after,
) => throw UnsupportedError('Background source reload requires station core.');
int nativeBackgroundEditionStartPlan(int edition, int enabled) =>
    throw UnsupportedError('Background source startup requires station core.');

int nativeBackgroundStartStep(int facts, int slot, bool zero) =>
    throw UnsupportedError('Background source startup requires station core.');
int nativeBackgroundStartDelay(int slot, int staggerMs) =>
    throw UnsupportedError('Background source startup requires station core.');
bool nativeBackgroundStartAdmit(int facts) =>
    throw UnsupportedError('Background source startup requires station core.');

final class NativeBackgroundStartClock {
  NativeBackgroundStartClock(void Function(int) onDue) {
    throw UnsupportedError('Native background startup clock unavailable');
  }
  void schedule(int id, int delayMs) =>
      throw UnsupportedError('No native clock');
  void scheduleSourceRetry(int id) =>
      throw UnsupportedError('No native source retry clock');
  bool debounceReload(int id, bool pendingForce, bool requestedForce) =>
      throw UnsupportedError('No native reload debounce clock');
  void cancel(int id) {}
  void close() {}
}

int nativeBackgroundStationVisibility(
  int previousOrder,
  int retained,
  bool visible,
) => throw UnsupportedError(
  'Background station visibility requires station core.',
);

final class NativeHostedActionClock {
  NativeHostedActionClock(void Function(int action) onDue){throw UnsupportedError('Native hosted action scheduling unavailable');}
  void retry()=>throw UnsupportedError('No native hosted clock');
  void reload(bool force)=>throw UnsupportedError('No native hosted clock');
  void cancel(){} void close(){}
}
