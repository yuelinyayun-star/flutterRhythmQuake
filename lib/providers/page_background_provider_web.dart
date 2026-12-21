import 'dart:js_interop';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

@JS('__rqPageBackground')
external _Api? get _installed;

extension type _Api(JSObject _) implements JSObject {
  external JSObject open();
  external JSString key(JSNumber i);
  external void close(JSObject owner);
  external JSNumber call(
    JSObject owner,
    JSNumber phase,
    JSNumber a,
    JSNumber b,
  );
  external JSString revision(JSObject owner);
  external JSString encode(JSUint8Array bytes);
  external JSUint8Array? decode(JSString encoded);
}

/// The Flutter side retains only the bytes and label handed to the renderer.
/// Rust owns mutation order, enabled/presence bits, revision and failure policy.
class PageBackgroundProvider with ChangeNotifier {
  PageBackgroundProvider() : _binding = _installed {
    final service = _binding;
    if (service != null) _owner = service.open();
  }
  final _Api? _binding;
  _Api get _api =>
      _binding ??
      (throw StateError('Required Rust Web page background unavailable'));
  late final JSObject _owner;
  String? _name;
  Uint8List? _bytes;
  bool _disposed = false;
  (int, int)? _closedView;
  int _op(int p, [int a = 0, int b = 0]) =>
      _api.call(_owner, p.toJS, a.toJS, b.toJS).toDartInt;
  int get _flags => _binding == null ? 0 : _closedView?.$1 ?? _op(0);
  bool get useCustom => (_flags & 1) != 0;
  String? get customPath => null;
  String? get customDisplayName => _name;
  Uint8List? get customBytes => _bytes;
  int get revision => _binding == null
      ? 0
      : _closedView?.$2 ?? int.parse(_api.revision(_owner).toDart);
  bool get hasCustomImage => (_flags & 2) != 0;
  String get statusLabel => _binding == null
      ? '自定义背景不可用（Rust Web 组件未就绪）'
      : useCustom && hasCustomImage
      ? '当前：自定义（${_name ?? '背景'}）'
      : '当前：默认背景';
  String get _enabled => _api.key(0.toJS).toDart;
  String get _nameKey => _api.key(1.toJS).toDart;
  String get _data => _api.key(2.toJS).toDart;
  Future<void> load(SharedPreferences prefs) async {
    // An unavailable Rust view does not read, clear, or rewrite existing settings.
    if (_binding == null) return;
    _op(4, (prefs.getBool(_enabled) ?? false) ? 1 : 0);
    _name = prefs.getString(_nameKey);
    final text = prefs.getString(_data);
    _bytes = text == null ? null : _api.decode(text.toJS)?.toDart;
    _op(5, _bytes?.length ?? 0);
    notifyListeners();
  }

  Future<bool> setCustomImage(String sourcePath) async => false;
  Future<bool> setCustomImageBytes(Uint8List bytes, String name) =>
      _run(1, bytes: bytes, name: name);
  Future<void> restoreDefault() async {
    await _run(2);
  }

  Future<void> enableSavedCustom() async {
    await _run(3);
  }

  Future<void> clearCustomImage() async {
    await _run(4);
  }

  Future<bool> _run(int command, {Uint8List? bytes, String? name}) async {
    if (_binding == null) throw StateError('自定义背景不可用（Rust Web 组件未就绪）');
    final ticket = _op(1, command, bytes?.length ?? 0);
    if (ticket == 0) return false;
    SharedPreferences? prefs;
    try {
      while (true) {
        final cmd = _op(2, ticket);
        switch (cmd) {
          case 1:
            prefs = await SharedPreferences.getInstance();
          case 2:
            await prefs!.setString(_data, _api.encode(bytes!.toJS).toDart);
          case 3:
            await prefs!.setString(_nameKey, name!);
          case 4:
            await prefs!.setBool(_enabled, true);
          case 5:
            await prefs!.setBool(_enabled, false);
          case 6:
            await prefs!.remove(_data);
          case 7:
            await prefs!.remove(_nameKey);
          case 10:
            _bytes = Uint8List.fromList(bytes!);
            _name = name;
            notifyListeners();
            return true;
          case 11:
            notifyListeners();
            return true;
          case 12:
            _bytes = null;
            _name = null;
            notifyListeners();
            return true;
          default:
            throw StateError('Invalid Rust page background storage command');
        }
      }
    } catch (_) {
      if (_op(3, ticket) != 0) return false;
      rethrow;
    } finally {
      _retireWhenIdle();
    }
  }

  void _retireWhenIdle() {
    if (_binding != null && _disposed && _closedView == null && _op(6) == 0) {
      final frozen = (_flags, revision);
      _api.close(_owner);
      _closedView = frozen;
    }
  }

  @override
  void dispose() {
    super.dispose();
    _disposed = true;
    _retireWhenIdle();
  }
}
