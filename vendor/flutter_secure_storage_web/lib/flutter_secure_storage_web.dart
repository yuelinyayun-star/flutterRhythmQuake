import 'dart:js_interop';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';

@JS('document.baseURI')
external String get _base;
extension type _Host(JSObject _) implements JSObject {
  external JSPromise<JSString?> readRecord(String area, String key);
  external JSPromise<JSAny?> writeRecord(String area, String key, String value);
  external bool containsRecord(String area, String key);
  external void deleteRecord(String area, String key);
  external void deleteAllRecords();
  external JSPromise<JSArray<JSArray<JSString>>> listRecords(String area);
}
/// Registration and typed marshaling only; no copy of app authentication state.
final class FlutterSecureStorageWeb extends FlutterSecureStoragePlatform {
  static void registerWith(Registrar registrar) {
    FlutterSecureStoragePlatform.instance = FlutterSecureStorageWeb();
  }
  static _Host? _ready;
  static Future<_Host>? _opening;
  static Future<_Host> get _load => _opening ??= _open();
  static Future<_Host> _open() async {
    try {
      final uri=Uri.parse(_base).resolve('assets/packages/flutter_secure_storage_web/assets/rq_secure_storage_host.mjs');
      return _ready = _Host(await importModule(uri.toString().toJS).toDart);
    } catch (_) {
      _opening=null;
      rethrow;
    }
  }
  @override
  Future<bool> containsKey({required String key, required Map<String,String> options}) async =>
      (_ready ?? await _load).containsRecord(options['publicKey']!, key);
  @override
  Future<void> delete({required String key, required Map<String,String> options}) async =>
      (_ready ?? await _load).deleteRecord(options['publicKey']!, key);
  @override
  Future<void> deleteAll({required Map<String,String> options}) async =>
      (_ready ?? await _load).deleteAllRecords();
  @override
  Future<String?> read({required String key, required Map<String,String> options}) async =>
      (await (_ready ?? await _load).readRecord(options['publicKey']!, key).toDart)?.toDart;
  @override
  Future<void> write({required String key, required String value, required Map<String,String> options}) async {
    await (_ready ?? await _load).writeRecord(options['publicKey']!,key,value).toDart;
  }
  @override
  Future<Map<String,String>> readAll({required Map<String,String> options}) async {
    final pairs=await (_ready ?? await _load).listRecords(options['publicKey']!).toDart;
    return {for(final pair in pairs.toDart) pair.toDart[0].toDart:pair.toDart[1].toDart};
  }
}
