import 'dart:async';
import 'source_lifecycle_wasm_web.dart';

/// The only Dart state here is awaitable host I/O. Rust decides when a new
/// connection may pass and latches failures even after further successful closes.
class SourceConnectionBarrier {
  late final _core=SourceLifecycleState();
  Completer<void>? _quiescent;
  void close(Future<void> Function() operation){
    // Start first: synchronous reentrant wait() must not wait for its own close.
    final finishing=Future<void>.sync(operation);
    _core.step(1);_quiescent??=Completer<void>();
    void settle(bool failed){final state=_core.step(2,failed?1:0);if(state!=1){final wake=_quiescent;_quiescent=null;wake?.complete();}}
    unawaited(finishing.then<void>((_)=>settle(false),onError:(Object error,StackTrace stack)=>settle(true)));
  }
  Future<void> wait()async{for(;;){switch(_core.step(3)){
    case 0:return;
    case 1:await _quiescent!.future;
    case 2:throw StateError('Previous connection shutdown was not confirmed');
    default:throw StateError('Invalid Rust connection barrier');
  }}}
}
class SourceActivityWatchdog {
  SourceActivityWatchdog(this.interval,{this.grace=const Duration(seconds:20)});
  final Duration interval, grace;
  late final _core=SourceLifecycleState();
  void reset(DateTime now){_core.step(4,now.microsecondsSinceEpoch);}
  bool mayDeclareStale(DateTime now)=>_core.step(5,now.microsecondsSinceEpoch,interval.inMicroseconds,grace.inMicroseconds)==1;
}
Future<T> sourceReady<T>(Future<T> ready,Duration timeout,{DateTime Function()? now}){
  final clock=now??DateTime.now;final state=SourceLifecycleState();
  try{state.step(6,clock().microsecondsSinceEpoch,timeout.inMicroseconds);
    final result=ready.timeout(timeout,onTimeout:(){
       final grace=state.step(7,clock().microsecondsSinceEpoch);
       if(grace>0)return ready.timeout(Duration(microseconds:grace));
       throw TimeoutException('Source handshake timed out',timeout);
    });
    // Return the same timeout future without inserting an extra completion turn.
    unawaited(result.then<void>((_)=>state.dispose(),onError:(Object _,StackTrace __)=>state.dispose()));return result;
  }catch(_){state.dispose();rethrow;}
}
// Cancellation here only disposes a host subscription; socket closure is
// accounted separately by the Rust gate. Do not turn advisory cancel errors
// into confirmed transport shutdown or business events.
void cancelSourceSubscription(StreamSubscription<dynamic>? subscription){
 if(subscription==null)return;
 try{unawaited(subscription.cancel().catchError((Object _){}));}catch(_){}
}