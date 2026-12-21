typedef YahooPreviewId = ({String source, int generation, int revision, int stamp, int sequence, int version});
enum YahooFirstFrameAction { none, fallback, archivedFallback, commit, cancel }

/// Starts only after the archive attempt has resolved. A no-window attempt
/// may commit while not recording, but must never mint an archive receipt.
class YahooFirstFrameProtocol {
  YahooFirstFrameProtocol(this.id, {required this.recorded});
  final YahooPreviewId id;
  final bool recorded;
  bool _done = false;
  YahooFirstFrameAction visualAck(YahooPreviewId ack, {required bool recording}) {
    if (_done || ack != id) return YahooFirstFrameAction.none;
    if (!recorded && recording) return expire();
    return _finish(YahooFirstFrameAction.commit);
  }
  YahooFirstFrameAction expire() => _finish(recorded ? YahooFirstFrameAction.archivedFallback : YahooFirstFrameAction.fallback);
  YahooFirstFrameAction sourceChanged() => _finish(YahooFirstFrameAction.cancel);
  YahooFirstFrameAction _finish(YahooFirstFrameAction action) {
    if (_done) return YahooFirstFrameAction.none;
    _done = true;
    return action;
  }
}
