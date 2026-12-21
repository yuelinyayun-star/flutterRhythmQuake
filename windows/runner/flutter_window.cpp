#include "flutter_window.h"
#include "windows_sapi_probe_host.h"
#include "windows_sapi_control_host.h"

#include <optional>

#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  rq_sapi::RegisterProbe(flutter_controller_->engine()->messenger());
  rq_sapi::RegisterControl(flutter_controller_->engine()->messenger());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  external_subtitle_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "flutterrhythmquake/external_subtitle",
          &flutter::StandardMethodCodec::GetInstance());
  external_subtitle_channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        if (call.method_name() == "close") {
          if (external_subtitle_) external_subtitle_->Hide();
          result->Success();
          return;
        }
        if (call.method_name() != "present") {
          result->NotImplemented();
          return;
        }
        const auto* lines = call.arguments()
                                ? std::get_if<flutter::EncodableList>(
                                      call.arguments())
                                : nullptr;
        if (!lines) {
          result->Error("external_subtitle_arguments");
          return;
        }
        if (!external_subtitle_) {
          external_subtitle_ = std::make_unique<ExternalSubtitleWindow>();
        }
        if (external_subtitle_->Present(GetHandle(), *lines)) {
          result->Success();
        } else {
          result->Error("external_subtitle_window");
        }
      });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_ && flutter_controller_->engine()) {
    // Drop the last engine lease while the engine is still present; Rust
    // revokes this window's ticket only, including jobs waiting off-thread.
    flutter_controller_->engine()->messenger()->SetMessageHandler(
        rq_sapi::kControlChannel, nullptr);
  }
  external_subtitle_channel_.reset();
  external_subtitle_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
