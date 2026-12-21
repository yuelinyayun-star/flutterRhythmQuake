import 'package:flutter/foundation.dart';

import '../../services/native_eew_camera_follow_stub.dart'
    if (dart.library.io) '../../services/native_eew_camera_follow_io.dart';

class EewWaveCameraFollowGate {
  EewWaveCameraFollowGate({@visibleForTesting bool? useNative})
    : _requiresNative = useNative ?? NativeEewCameraFollowGate.supported {
    if (_requiresNative) {
      if (NativeEewCameraFollowGate.available) {
        _delegate = NativeEewCameraFollowGate();
      } else {
        _reportUnavailable();
      }
    }
  }

  final bool _requiresNative;
  NativeEewCameraFollowGate? _delegate;

  static bool _reportedUnavailable = false;
  static void _reportUnavailable() {
    if (_reportedUnavailable) return;
    _reportedUnavailable = true;
    debugPrint(
      'Rust EEW camera follow disabled: ${NativeEewCameraFollowGate.unavailableReason}',
    );
  }

  static const Duration holdAtMinimumZoom = Duration(seconds: 10);

  String _eventSignature = '';
  DateTime? _minimumZoomReachedAt;
  bool _released = false;

  bool get released =>
      _requiresNative ? (_delegate?.released ?? true) : _released;

  bool syncEvents(Iterable<String> eventKeys, DateTime now) {
    if (_requiresNative) return _delegate?.syncEvents(eventKeys, now) ?? true;
    final keys = eventKeys.toSet().toList()..sort();
    final nextSignature = keys.join('|');
    if (nextSignature != _eventSignature) {
      _eventSignature = nextSignature;
      _minimumZoomReachedAt = null;
      _released = false;
    }

    if (_eventSignature.isEmpty) {
      _minimumZoomReachedAt = null;
      _released = false;
      return false;
    }

    if (!_released &&
        _minimumZoomReachedAt != null &&
        now.difference(_minimumZoomReachedAt!) >= holdAtMinimumZoom) {
      _released = true;
    }
    return _released;
  }

  void noteTargetZoom({
    required double targetZoom,
    required double minimumZoom,
    required DateTime now,
  }) {
    if (_requiresNative) {
      _delegate?.noteTargetZoom(targetZoom, minimumZoom, now);
      return;
    }
    if (_eventSignature.isEmpty || _released) return;
    if (targetZoom <= minimumZoom + 0.0001) {
      _minimumZoomReachedAt ??= now;
    }
  }
}

List<T> eewCameraFocusEvents<T>({
  required List<T> events,
  required bool splitDistant,
  required T? currentEvent,
  @visibleForTesting bool? useNative,
}) {
  // Keep distant EEWs on the carousel target even after wave follow releases.
  if (useNative ?? NativeEewCameraFollowGate.supported) {
    if (!NativeEewCameraFollowGate.available) {
      EewWaveCameraFollowGate._reportUnavailable();
      return events;
    }
    if (NativeEewCameraFollowGate.focusSingle(
      splitDistant,
      currentEvent != null,
    )) {
      return <T>[currentEvent as T];
    }
  } else if (splitDistant && currentEvent != null) {
    return <T>[currentEvent];
  }
  return events;
}
