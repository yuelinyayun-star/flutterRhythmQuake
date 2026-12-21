import '../models/tsunami_message.dart';

/// Layer D of the architecture plan: the tsunami bulletins in force, and how
/// each source's bulletin changed (KEVi's TsunamiInformationTrigger kinds).
enum TsunamiChangeKind { issued, upgraded, updated, downgraded, cleared }

class TsunamiChange {
  const TsunamiChange({
    required this.source,
    required this.kind,
    required this.grade,
    this.message,
  });

  final TsunamiSource source;
  final TsunamiChangeKind kind;

  /// Grade after the change ([TsunamiGrade.none] when cleared).
  final TsunamiGrade grade;
  final TsunamiMessage? message;

  /// 大津波警報 / 津波警報 or an equivalent warning of another agency.
  bool get isWarningLevel => grade.index >= TsunamiGrade.warning.index;

  /// KEVi switches on issued, upgraded and updated; never on downgraded.
  bool get switchesView =>
      kind == TsunamiChangeKind.issued ||
      kind == TsunamiChangeKind.upgraded ||
      kind == TsunamiChangeKind.updated;
}

/// Tracks the displayable bulletin of every source. A bulletin counts while
/// [TsunamiMessage.isDisplayableAt] holds and it is not a cancellation.
class TsunamiTracker {
  final _current = <TsunamiSource, TsunamiMessage>{};
  DateTime? _lastClearedAt;

  Iterable<TsunamiMessage> get inForce => _current.values;
  bool get isActive => _current.isNotEmpty;

  TsunamiGrade get highestGrade => _current.values.fold(
    TsunamiGrade.none,
    (max, m) => m.grade.index > max.index ? m.grade : max,
  );

  /// When the last bulletin in force went away (for the view entry that
  /// stays a while after clearing).
  DateTime? get lastClearedAt => _lastClearedAt;

  static String _revision(TsunamiMessage m) =>
      '${m.id}|${m.reportNumber}|${m.reportTime}|${m.grade.name}|${m.areas.length}';

  List<TsunamiChange> update(Iterable<TsunamiMessage?> messages, DateTime now) {
    final changes = <TsunamiChange>[];
    final seen = <TsunamiSource>{};
    for (final message in messages) {
      if (message == null) continue;
      seen.add(message.source);
      final previous = _current[message.source];
      final inForce =
          !message.isCancellation &&
          message.grade != TsunamiGrade.none &&
          message.isDisplayableAt(now);
      if (!inForce) {
        if (previous != null) {
          _current.remove(message.source);
          changes.add(
            TsunamiChange(
              source: message.source,
              kind: TsunamiChangeKind.cleared,
              grade: TsunamiGrade.none,
              message: message,
            ),
          );
        }
        continue;
      }
      _current[message.source] = message;
      final TsunamiChangeKind? kind;
      if (previous == null) {
        kind = TsunamiChangeKind.issued;
      } else if (message.grade.index > previous.grade.index) {
        kind = TsunamiChangeKind.upgraded;
      } else if (message.grade.index < previous.grade.index) {
        kind = TsunamiChangeKind.downgraded;
      } else if (_revision(message) != _revision(previous)) {
        kind = TsunamiChangeKind.updated;
      } else {
        kind = null;
      }
      if (kind != null) {
        changes.add(
          TsunamiChange(
            source: message.source,
            kind: kind,
            grade: message.grade,
            message: message,
          ),
        );
      }
    }
    // A source that no longer publishes anything has cleared too.
    for (final source in _current.keys.toList()) {
      if (seen.contains(source)) continue;
      _current.remove(source);
      changes.add(
        TsunamiChange(
          source: source,
          kind: TsunamiChangeKind.cleared,
          grade: TsunamiGrade.none,
        ),
      );
    }
    if (changes.any((c) => c.kind == TsunamiChangeKind.cleared) &&
        _current.isEmpty) {
      _lastClearedAt = now;
    }
    return changes;
  }
}
