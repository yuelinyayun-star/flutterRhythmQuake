#ifndef RUNNER_WINDOWS_SAPI_PROBE_HOST_H_
#define RUNNER_WINDOWS_SAPI_PROBE_HOST_H_
#include <windows.h>
#include <flutter/binary_messenger.h>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <memory>
#include <stdexcept>
#include <string>
namespace rq_sapi {
inline constexpr char kProbeChannel[] = "rhythmquake/windows_sapi/probe_v1";
inline std::filesystem::path DllPath() {
  const wchar_t* key=L"RQ_STATION_CORE_LIBRARY";
  DWORD n=GetEnvironmentVariableW(key,nullptr,0);
  if(n) {
    std::wstring v(n,L'\0'); DWORD s=GetEnvironmentVariableW(key,v.data(),n);
    if(!s||s>=n) throw std::runtime_error("DLL override unavailable");
    v.resize(s); std::filesystem::path p(v);
    if(!p.is_absolute()) throw std::runtime_error("DLL override must be absolute");
    return p;
  }
  std::wstring exe(32768,L'\0');
  n=GetModuleFileNameW(nullptr,exe.data(),static_cast<DWORD>(exe.size()));
  if(!n||n>=exe.size()) throw std::runtime_error("executable path unavailable");
  exe.resize(n);return std::filesystem::path(exe).parent_path()/L"rq_station_core.dll";
}
template<typename F> F Proc(HMODULE lib,const char* name) {
  auto addr=GetProcAddress(lib,name); if(!addr) throw std::runtime_error(name);
  F f;static_assert(sizeof(f)==sizeof(addr));std::memcpy(&f,&addr,sizeof(f));return f;
}
inline void Probe(const flutter::BinaryReply& reply) {
  // Own a reference to the exact DLL through the final release of Rust bytes.
  struct Lib { HMODULE h; ~Lib(){ if(h) FreeLibrary(h); } };
  Lib lib{LoadLibraryExW(DllPath().c_str(),nullptr,
      LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_DEFAULT_DIRS)};
  if(!lib.h) throw std::runtime_error("cannot load station core DLL");
  if(Proc<uint32_t(*)()>(lib.h,"rq_station_core_abi_version")()!=1)
    throw std::runtime_error("unsupported station core ABI");
  auto probe=Proc<uint8_t*(*)(size_t*)>(lib.h,"rq_windows_tts_probe");
  auto release=Proc<void(*)(uint8_t*,size_t)>(lib.h,"rq_windows_tts_free");
  size_t size=0; auto ptr=probe(&size);
  if(!ptr) throw std::runtime_error("no Rust probe response");
  struct Buffer { decltype(release) free; uint8_t* p; size_t n; ~Buffer(){free(p,n);} };
  Buffer output{release,ptr,size};
  reply(output.p,output.n);
}
inline void Failed(const flutter::BinaryReply& reply,const char* fixed_reason) {
  // Fixed ASCII messages only, never external data.
  std::string out="{\"state\":\"check_failed\",\"voices\":[],\"message\":\"";
  out+=fixed_reason;out+="\"}";reply(reinterpret_cast<const uint8_t*>(out.data()),out.size());
}
inline void CALLBACK RunProbe(PTP_CALLBACK_INSTANCE,void* ctx) {
  std::unique_ptr<flutter::BinaryReply> r(static_cast<flutter::BinaryReply*>(ctx));
  try{Probe(*r);}catch(const std::runtime_error& e){Failed(*r,e.what());}
  catch(...){Failed(*r,"native Windows speech probe failed");}
}
inline void RegisterProbe(flutter::BinaryMessenger* messenger) {
  // SDK's ForwardToHandler retains and locks its messenger for a reply from
  // any thread, dropping stale replies after engine destruction.
  messenger->SetMessageHandler(kProbeChannel,[](const uint8_t*,size_t,flutter::BinaryReply reply) {
    auto cb=std::make_unique<flutter::BinaryReply>(std::move(reply));
    auto raw=cb.release();
    if(!TrySubmitThreadpoolCallback(RunProbe,raw,nullptr)){ cb.reset(raw);Failed(*cb,"cannot schedule Windows speech probe"); }
  });
}
} // namespace rq_sapi
#endif
