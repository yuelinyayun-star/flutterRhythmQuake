import 'dart:async';
import 'native_background_api_policy.dart';
/// Rust owns coalescing, force accumulation, token freshness and deadlines.
/// All callers in one batch share a host Future for the actual dispatch.
final class HostedSourceReloadRequest{
  HostedSourceReloadRequest(this._dispatch);
  final Future<void> Function(bool force) _dispatch;
  NativeHostedActionClock? _clock;
  Completer<void>? _pending;
  Future<void> request(bool force){
    final done=_pending??=Completer<void>();
    try{(_clock??=NativeHostedActionClock(_due)).reload(force);}
    catch(e,s){_clear();done.completeError(e,s);}
    return done.future;
  }
  void _clear(){_pending=null;_clock?.close();_clock=null;}
  void _due(int action){
    final pending=_pending!;
    _clear();
    unawaited(()async{try{await _dispatch(action==3);pending.complete();}catch(e,s){pending.completeError(e,s);}}());
  }
}
