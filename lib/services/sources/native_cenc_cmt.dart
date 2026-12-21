import 'native_cenc_cmt_types.dart';

abstract final class NativeCencCmt {
  static const supported = false;
  static const selectedByBuild = false;
  static Never _unavailable() => throw UnsupportedError('CENC CMT HTML');
  static void requireAbi() => _unavailable();
  static List<CencNativeCmtRequest> get requests => _unavailable();
  static Duration get period => _unavailable();
  static Duration get timeout => _unavailable();
  static bool acceptsStatus(int status) => _unavailable();
  static bool idle(bool active) => _unavailable();
  static bool generationMatches(int active, int expected) => _unavailable();
  static List<Object> transition(int op, List<Object> state) => _unavailable();
  static List<Map<String, dynamic>> parse(String html, String review) => _unavailable();
  static List<Map<String, dynamic>> merge(List<List<Map<String, dynamic>>> rows) => _unavailable();
}
