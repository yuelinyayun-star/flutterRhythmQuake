import 'dart:js_interop';
import '../../models/quake_message.dart';
import 'source_admission_interface.dart';
export 'source_admission_interface.dart' show SourceAdmission;
@JS('__rqSourceAdmissionV1') external _API? get _native;
extension type _API(JSObject _) implements JSObject {
 external JSObject create();
 external void close(JSObject owner);
 external bool accept(JSObject owner,int source,String id,double report,bool hasReport,bool history,bool information,int nowUs);
}
SourceAdmission openSourceAdmission()=>_WebAdmission();
final class _WebAdmission implements SourceAdmission{
 final _API _api;
 late final JSObject _owner=_api.create();
 _WebAdmission():_api=_native??(throw UnsupportedError('Shared Rust source admission is required on Web'));
 @override bool accept(QuakeMessage event)=>_api.accept(_owner,event.source.index,event.eventId,(event.reportNumber??0).toDouble(),event.reportNumber!=null,event.isHistory,event.isInfoEvent,DateTime.now().microsecondsSinceEpoch);
 @override void close()=>_api.close(_owner);
}
