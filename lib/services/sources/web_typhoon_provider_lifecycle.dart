/// Non-UI ownership shim for an explicitly injected typhoon candidate.
final class WebTyphoonProviderLifecycle<T> {
  WebTyphoonProviderLifecycle({
    required this.start,
    required this.refresh,
    required this.stop,
    required this.abandon,
    required this.publish,
    required this.reportFailure,
  });

  final Future<void> Function() start;
  final Future<void> Function() refresh;
  final Future<void> Function() stop;
  final void Function() abandon;
  final void Function(List<T>) publish;
  final void Function(Object, StackTrace) reportFailure;

  bool _enabled = false;
  bool _detached = false;
  int _epoch = 0;

  void acceptsSnapshot(List<T> rows) {
    if (!_detached && _enabled) publish(rows);
  }

  Future<void> setEnabled(bool enabled) async {
    if (_detached || (!enabled && !_enabled)) return;
    final alreadyEnabled = _enabled;
    _enabled = enabled;
    final ticket = ++_epoch;
    try {
      if (!enabled) {
        await stop();
      } else if (alreadyEnabled) {
        await refresh();
      } else {
        await start();
      }
    } catch (error, stack) {
      if (!_detached && ticket == _epoch) {
        // Restart on the next explicit enable, never delegate to a second owner.
        _enabled = false;
        try {
          await stop();
        } catch (_) {
          // Original error owns this failure; the Worker may already be gone.
        }
        if (!_detached && ticket == _epoch) reportFailure(error, stack);
      }
    }
  }

  /// Called synchronously before disconnecting or closing the existing Worker.
  void detach() {
    if (_detached) return;
    _detached = true;
    _enabled = false;
    ++_epoch;
    abandon();
  }
}
