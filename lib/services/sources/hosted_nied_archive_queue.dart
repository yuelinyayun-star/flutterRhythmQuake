import 'dart:async';

/// Ordered archival IO, independent from detector input and display delivery.
/// A failed entry is returned to its caller; it cannot poison later writes.
final class HostedNiedArchiveQueue {
  Future<void> _tail = Future<void>.value();
  Future<void> get drained => _tail;
  Future<void> enqueue(Future<void> Function() write) {
    final next = _tail.then((_) => write());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }
}
