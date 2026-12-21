#ifndef RUNNER_WINDOWS_SAPI_CONTROL_HOST_H_
#define RUNNER_WINDOWS_SAPI_CONTROL_HOST_H_
#include "windows_sapi_probe_host.h"
#include <utility>
#include <vector>
#include <mutex>
namespace rq_sapi {
inline constexpr char kControlChannel[]="rhythmquake/windows_sapi/control_v1";
class SessionApi {
 public:
 HMODULE dll;
 uint64_t (*open)();uint64_t(*begin)(uint64_t);uint64_t(*cancel)(uint64_t);uint64_t(*close)(uint64_t);
 uint32_t(*finish)(uint64_t,uint64_t);
 uint8_t*(*synth)(const uint8_t*,size_t,uint64_t,uint64_t,size_t*);
 uint64_t(*abort)();size_t(*outputs)();void(*release)(uint8_t*,size_t);
 SessionApi():dll(LoadLibraryExW(DllPath().c_str(),nullptr,LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)){
  if(!dll)throw std::runtime_error("cannot load station core DLL");
  try{
   if(Proc<uint32_t(*)()>(dll,"rq_station_core_abi_version")()!=1)throw std::runtime_error("unsupported station core ABI");
   open=Proc<decltype(open)>(dll,"rq_windows_sapi_session_open_v1");begin=Proc<decltype(begin)>(dll,"rq_windows_sapi_session_begin_v1");
   cancel=Proc<decltype(cancel)>(dll,"rq_windows_sapi_session_cancel_v1");close=Proc<decltype(close)>(dll,"rq_windows_sapi_session_close_v1");
   finish=Proc<decltype(finish)>(dll,"rq_windows_sapi_session_finish_v1");synth=Proc<decltype(synth)>(dll,"rq_windows_sapi_session_synthesize_v1");
   abort=Proc<decltype(abort)>(dll,"rq_windows_tts_abort");outputs=Proc<decltype(outputs)>(dll,"rq_windows_tts_outputs");
   release=Proc<decltype(release)>(dll,"rq_windows_tts_free");
  }catch(...){FreeLibrary(dll);throw;}
 }
 static SessionApi& Get(){static SessionApi a;return a;} // Rust SAPI worker persists for the process.
};
inline void ControlError(const flutter::BinaryReply& r,const std::string& why){
 std::string s="{\"ok\":false,\"error\":\"";
 for(unsigned char c:why){if(c=='"'||c=='\\')s.push_back('\\');s.push_back(c>=32&&c<127?static_cast<char>(c):'?');}
 s+="\"}";r(reinterpret_cast<const uint8_t*>(s.data()),s.size());
}
// Only correlates replies to Rust-issued tokens. Rust alone decides admission,
// cancellation and completion. Never call an engine callback holding this lock.
struct ReplyPort {
 std::mutex mutex;uint64_t session=0,reply_token=0;flutter::BinaryReply sink;
 std::pair<uint64_t,uint64_t> Begin(const flutter::BinaryReply& r){
  std::lock_guard<std::mutex> g(mutex);auto& a=SessionApi::Get();
  if(!session){session=a.open();if(!session)throw std::runtime_error("Windows SAPI session unavailable");}
  auto copy=r; // allocate callback storage before reserving Rust state
  auto token=a.begin(session);
  if(token){reply_token=token;sink=std::move(copy);}return {session,token};
 }
 flutter::BinaryReply Take(uint64_t token){
  if(!token||token!=reply_token)return {};reply_token=0;return std::move(sink);
 }
 flutter::BinaryReply Finish(uint64_t id,uint64_t token){
  std::lock_guard<std::mutex> g(mutex);if(!session||session!=id||!SessionApi::Get().finish(id,token))return {};return Take(token);
 }
 uint64_t Cancel(bool close=false){
  uint64_t t=0;flutter::BinaryReply r;
  {std::lock_guard<std::mutex> g(mutex);if(!session)return 0;
   auto& a=SessionApi::Get();t=close?a.close(session):a.cancel(session);if(close)session=0;r=Take(t);}
  if(r)ControlError(r,"Windows SAPI synthesis cancelled");return t;
 }
};
struct EngineLease {std::shared_ptr<ReplyPort> port=std::make_shared<ReplyPort>();~EngineLease(){port->Cancel(true);}};
struct SpeechJob{std::shared_ptr<ReplyPort> port;uint64_t session,token;std::vector<uint8_t> wire;};
inline void CALLBACK RunSpeech(PTP_CALLBACK_INSTANCE,void* raw){
 std::unique_ptr<SpeechJob> job(static_cast<SpeechJob*>(raw));auto& a=SessionApi::Get();
 size_t n=0;auto p=a.synth(job->wire.data(),job->wire.size(),job->session,job->token,&n);
 struct Output{SessionApi& a;uint8_t* p;size_t n;~Output(){if(p)a.release(p,n);}} output{a,p,n};
 auto cb=job->port->Finish(job->session,job->token);
 if(cb){if(output.p)cb(output.p,output.n);else ControlError(cb,"no Rust synthesis result");}
}
using QueueSpeech=bool(*)(SpeechJob*);
inline bool SubmitSpeech(SpeechJob* p){return TrySubmitThreadpoolCallback(RunSpeech,p,nullptr)!=FALSE;}
inline void RegisterControl(flutter::BinaryMessenger* m,QueueSpeech enqueue=SubmitSpeech){
 auto lease=std::make_shared<EngineLease>();
 m->SetMessageHandler(kControlChannel,[lease,enqueue](const uint8_t* w,size_t n,flutter::BinaryReply r){
  try{
   if(w&&n&&w[0]=='{'){
    // Allocate request storage before asking Rust to reserve a ticket.
    auto j=std::make_unique<SpeechJob>(SpeechJob{lease->port,0,0,std::vector<uint8_t>(w,w+n)});
    const auto ids=lease->port->Begin(r);
    if(!ids.second){ControlError(r,"Concurrent SAPI synthesis");return;}
    j->session=ids.first;j->token=ids.second;auto raw=j.release();
    if(!enqueue(raw)){j.reset(raw);auto cb=lease->port->Finish(ids.first,ids.second);if(cb)ControlError(cb,"cannot schedule Windows speech job");}
    return;
   }
   auto is=[&](const char* x){return w&&n==std::strlen(x)&&std::memcmp(w,x,n)==0;};std::string out;
   if(is("\"cancelActive\""))out=std::to_string(lease->port->Cancel());
   else if(is("\"abort\"")){lease->port->Cancel();out=std::to_string(SessionApi::Get().abort());}
   else if(is("\"outputs\""))out=std::to_string(SessionApi::Get().outputs());else {ControlError(r,"unknown Windows speech command");return;}
   r(reinterpret_cast<const uint8_t*>(out.data()),out.size());
  }catch(const std::exception& e){ControlError(r,e.what());}catch(...){ControlError(r,"Windows speech host failed");}
 });
}
} // namespace rq_sapi
#endif
