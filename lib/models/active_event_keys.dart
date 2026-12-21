import 'dart:collection';

/// Binds an owner's current active-key rows to the host's presentation objects.
/// Neither source identity nor admission is calculated here.
final class ActiveEventKeys<T extends Object> {
  ActiveEventKeys.empty() : _keys = const {};

  ActiveEventKeys.bind(
    Iterable<T> active,
    Map<int, T> pool,
    Iterable<(int, String)> keys,
  ) : _keys = _bind(active, pool, keys);

  final Map<T, String> _keys;

  String? operator [](T event) => _keys[event];

  static Map<T, String> _bind<T extends Object>(
    Iterable<T> active,
    Map<int, T> pool,
    Iterable<(int, String)> keys,
  ) {
    final visible = Set<T>.identity()..addAll(active);
    final result = Map<T, String>.identity();
    for (final (token, key) in keys) {
      final view = pool[token];
      if (view != null && visible.contains(view)) result[view] = key;
    }
    return UnmodifiableMapView(result);
  }
}
