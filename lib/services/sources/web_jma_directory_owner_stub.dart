final class WebJmaDirectoryOwner {
  WebJmaDirectoryOwner({
    required bool satellite,
    required void Function(Map<String, dynamic>?) onFrame,
  }) {
    throw UnsupportedError('Rust/Wasm JMA directory unavailable');
  }
  void start(Duration interval, {int attempts = 1}) {}
  void stop({bool clear = false}) {}
  Future<void> fetch({int attempts = 1}) async {}
  void dispose() {}
}
