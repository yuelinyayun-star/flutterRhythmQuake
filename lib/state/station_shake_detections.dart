import 'package:flutter/foundation.dart';

/// Station networks currently detecting shaking on the phone map: network
/// name (kma, trem, palert, ...) → number of detecting points. Published by
/// the map (phone only, the same points its camera focuses on) and read by
/// SeismicFeed for switch rules 5 and 6. NIED is graded separately through
/// StationEventTracker and is not listed here.
final stationShakeDetections = ValueNotifier<Map<String, int>>(const {});
