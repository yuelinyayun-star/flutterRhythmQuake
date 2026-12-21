import 'dart:async';
import 'native_background_api_policy.dart';
/// Only calls the host reload after Rust has claimed the current retry.
final class HostedSourceRetry {
  HostedSourceRetry({required this.reload,required this.reportUnavailable});
  final Future<void> Function() reload;
  final void Function(Object,StackTrace) reportUnavailable;
  NativeHostedActionClock? _clock;
  bool _disposed=false;
  void cancel()=>_clock?.cancel();
  void afterFailure(){
    if(_disposed)return;
    try{
      final clock=_clock??=NativeHostedActionClock((action){if(action==1)unawaited(reload());});
      clock.retry();
    }catch(error,stack){_clock?.cancel();reportUnavailable(error,stack);}
  }
  void dispose(){if(_disposed)return;_disposed=true;_clock?.close();_clock=null;}
}
