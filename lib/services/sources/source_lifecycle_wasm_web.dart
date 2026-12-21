import 'dart:js_interop';
@JS('__rqSourceConnectionLifecycleV1') external _Bridge? get _installed;
extension type _Bridge(JSObject _) implements JSObject {external JSObject create();external double step(JSObject state,int op,double x,double y,double z);}
final class SourceLifecycleState {
 static _Bridge get _bridge=>_installed??(throw StateError('Required Web Rust source lifecycle ABI v1 unavailable'));
 JSObject? _state;
 SourceLifecycleState(){_state=_bridge.create();}
 int step(int op,[int x=0,int y=0,int z=0]){final v=_bridge.step(_state!,op,x.toDouble(),y.toDouble(),z.toDouble()).toInt();if(v==-3)throw RangeError('Connection time outside supported range');if(v<0)throw StateError('Rust source lifecycle rejected host operation $op ($v)');return v;}
 void dispose()=>_state=null;
}