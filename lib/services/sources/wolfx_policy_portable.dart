enum DetailAction { skip, observe, publish }

abstract interface class DetailHistory {
  DetailAction action(
    (String, String) key, {
    required bool live,
    required bool previous,
    required bool lpgm,
  });
  bool add((String, String) key);
  void finish();
  void close();
}

DetailHistory openDetailHistory() => _PortableDetailHistory();
bool detailFresh(int ageUs) => ageUs < 10000000;
bool detailLpgmCurrent(int ageUs, bool canceled, int maxLg) =>
    ageUs <= 60000000 && (canceled || maxLg >= 1);

final class _PortableDetailHistory implements DetailHistory {
  final _seen = <(String, String)>{};

  @override
  DetailAction action(
    (String, String) key, {
    required bool live,
    required bool previous,
    required bool lpgm,
  }) {
    if (live && !_seen.contains(key)) return DetailAction.publish;
    return previous || lpgm ? DetailAction.skip : DetailAction.observe;
  }

  @override
  bool add((String, String) key) => _seen.add(key);
  @override
  void finish() {
    while (_seen.length > 1024) {
      _seen.remove(_seen.first);
    }
  }

  @override
  void close() => _seen.clear();
}

typedef WolfxReview = ({String type, String label});

abstract interface class WolfxCatalogue {
  String? shindo(String? raw, String location);
  WolfxReview review(String raw);
  String cencEventId(
    Map<String, dynamic> entry,
    DateTime? originTime,
    double latitude,
    double longitude,
  );
  void close();
}

WolfxCatalogue? openCatalogue() => null;

typedef WolfxSubscriptions = ({
  List<String> messages,
  Duration interval,
  Duration cycle,
});

abstract interface class WolfxConnection {
  int get endpoint;
  int get failures;
  int start();
  void stop();
  bool current(int serial);
  bool canFail(int serial);
  void claimFailure();
  int retry({required bool handshakeFailed});
  void recovered();
}

WolfxConnection openConnection() => _PortableConnection();

final class _PortableConnection implements WolfxConnection {
  int _serial = 0;
  bool _failed = false;
  bool _stopped = false;
  @override
  int endpoint = 0;
  @override
  int failures = 0;

  @override
  int start() {
    _stopped = false;
    _failed = false;
    return ++_serial;
  }

  @override
  void stop() {
    _stopped = true;
    _serial++;
    recovered();
  }

  @override
  bool current(int serial) => !_stopped && serial == _serial;
  @override
  bool canFail(int serial) => current(serial) && !_failed;
  @override
  void claimFailure() => _failed = true;
  @override
  int retry({required bool handshakeFailed}) {
    if (handshakeFailed) endpoint = (endpoint + 1) % 3;
    final delay = (3 + failures).clamp(3, 10);
    failures++;
    return delay;
  }

  @override
  void recovered() => failures = 0;
}

const WolfxSubscriptions subscriptions = (
  messages: [
    'query_jmaeew',
    'query_cwaeew',
    'query_cenceew',
    'query_sceew',
    'query_fjeew',
    'query_jmaeqlist',
    'query_cenceqlist',
    'query_jmatsunami',
    'query_jmaspecialeq',
  ],
  interval: Duration(milliseconds: 1111),
  cycle: Duration(seconds: 10),
);
