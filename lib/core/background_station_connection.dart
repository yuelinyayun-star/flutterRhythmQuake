import '../services/native_background_api_policy_stub.dart'
    if (dart.library.io) '../services/native_background_api_policy_io.dart'
    as native;

/// Station feeds that can be paused independently on Android.
enum BackgroundStationConnection {
  nied('NIED 強震モニタ'),
  kma('KMA 实时测站'),
  snet('S-net'),
  trem('TREM RTS'),
  seisjs('Wolfx SeisJS'),
  palert('P-Alert'),
  lpgm('NIED 長周期地震動モニタ'),
  fdsn('FDSN / SeedLink'),
  fssn('FSSN 实时测站');

  const BackgroundStationConnection(this.label);

  final String label;

  bool get hostedByForegroundService => this != fssn;

  String get preferenceKey => 'background_station_${name}_enabled';

  bool readEnabled(bool? Function(String) read) => read(preferenceKey) ?? false;

  static Set<BackgroundStationConnection> paused({
    required bool uiVisible,
    required bool? Function(String) read,
  }) => {
    if (!uiVisible)
      for (final connection in values)
        if (!connection.readEnabled(read)) connection,
  };
}

typedef BackgroundStationVisibilityPlan = ({
  Set<BackgroundStationConnection> paused,
  Set<BackgroundStationConnection> changed,
});

BackgroundStationVisibilityPlan backgroundStationVisibilityPlan({
  required Set<BackgroundStationConnection> previous,
  required bool uiVisible,
  required bool? Function(String) read,
  bool? useNative,
}) {
  if (!(useNative ?? native.nativeBackgroundReloadSupported)) {
    final paused = BackgroundStationConnection.paused(
      uiVisible: uiVisible,
      read: read,
    );
    return (
      paused: paused,
      changed: {...previous.difference(paused), ...paused.difference(previous)},
    );
  }
  var previousOrder = 0;
  var slot = 0;
  for (final station in previous) {
    previousOrder |= (station.index + 1) << (slot++ * 4);
  }
  var retained = 0;
  if (!uiVisible) {
    for (final connection in BackgroundStationConnection.values) {
      if (read(connection.preferenceKey) == true) {
        retained |= 1 << connection.index;
      }
    }
  }
  final plan = native.nativeBackgroundStationVisibility(
    previousOrder,
    retained,
    uiVisible,
  );
  final paused = plan >> 40;
  var order = plan & ((1 << 36) - 1);
  final changed = <BackgroundStationConnection>{};
  while (order != 0) {
    changed.add(BackgroundStationConnection.values[(order & 0xf) - 1]);
    order >>= 4;
  }
  return (
    paused: {
      for (final connection in BackgroundStationConnection.values)
        if (paused & (1 << connection.index) != 0) connection,
    },
    changed: changed,
  );
}

/// Validate the installed backend before Android starts real source I/O.
void ensureBackgroundStationVisibilityBackend() {
  if (native.nativeBackgroundReloadSupported) {
    native.nativeBackgroundStationVisibility(0, 0, true);
  }
}

Future<void> applyBackgroundStationVisibility({
  required Set<BackgroundStationConnection> previous,
  required bool uiVisible,
  required bool? Function(String) read,
  required void Function(Set<BackgroundStationConnection>) save,
  required Future<void> Function(Set<BackgroundStationConnection>) apply,
}) async {
  final plan = backgroundStationVisibilityPlan(
    previous: previous,
    uiVisible: uiVisible,
    read: read,
  );
  // The established host operation publishes pause state before applying
  // station I/O, even if later host operations report an error.
  save(plan.paused);
  await apply(plan.changed);
}
