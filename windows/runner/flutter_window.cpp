#include "flutter_window.h"

#include <flutter/event_channel.h>
#include <flutter/event_stream_handler_functions.h>
#include <flutter/standard_method_codec.h>
#include <wtsapi32.h>

#include <chrono>
#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "keyboard_state.h"

namespace {

constexpr UINT_PTR kReviewActivityTimer = 1;
constexpr UINT kReviewCheckpointIntervalMs = 5000;

bool IsForeground(HWND hwnd) {
  return GetForegroundWindow() == hwnd && IsWindowVisible(hwnd) &&
         !IsIconic(hwnd);
}

bool IsSessionUnlocked() {
  LPWSTR buffer = nullptr;
  DWORD size = 0;
  if (!WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE,
                                   WTS_CURRENT_SESSION, WTSSessionInfoEx,
                                   &buffer, &size)) {
    return false;
  }
  const auto* info = reinterpret_cast<const WTSINFOEXW*>(buffer);
  const bool unlocked =
      size >= sizeof(WTSINFOEXW) && info->Level == 1 &&
      info->Data.WTSInfoExLevel1.SessionState == WTSActive &&
      info->Data.WTSInfoExLevel1.SessionFlags == WTS_SESSIONSTATE_UNLOCK;
  WTSFreeMemory(buffer);
  return unlocked;
}

int64_t NowMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(
             std::chrono::system_clock::now().time_since_epoch())
      .count();
}

int64_t AwakeMs() {
  ULONGLONG ticks = 0;
  QueryUnbiasedInterruptTime(&ticks);
  return static_cast<int64_t>(ticks / 10000);
}

}  // namespace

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
  RegisterReviewActivityChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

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
  if (power_notifications_) {
    UnregisterSuspendResumeNotification(power_notifications_);
    power_notifications_ = nullptr;
  }
  if (session_notifications_window_) {
    KillTimer(session_notifications_window_, kReviewActivityTimer);
    WTSUnRegisterSessionNotification(session_notifications_window_);
    session_notifications_window_ = nullptr;
  }
  review_activity_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::RegisterReviewActivityChannel() {
  using Value = flutter::EncodableValue;
  using Error = flutter::StreamHandlerError<Value>;
  power_notifications_ =
      RegisterSuspendResumeNotification(GetHandle(), DEVICE_NOTIFY_WINDOW_HANDLE);
  flutter::EventChannel<Value> channel(flutter_controller_->engine()->messenger(),
                                      "voicex/review_activity",
                                      &flutter::StandardMethodCodec::GetInstance());
  channel.SetStreamHandler(std::make_unique<flutter::StreamHandlerFunctions<Value>>(
      [this](const Value*, std::unique_ptr<flutter::EventSink<Value>>&& events)
          -> std::unique_ptr<Error> {
        const HWND hwnd = GetHandle();
        if (!session_notifications_window_) {
          if (!WTSRegisterSessionNotification(hwnd, NOTIFY_FOR_THIS_SESSION)) {
            events->Error("session_notifications",
                          "Could not monitor the Windows session");
            return nullptr;
          }
          session_notifications_window_ = hwnd;
        }
        if (!SetTimer(hwnd, kReviewActivityTimer, kReviewCheckpointIntervalMs,
                      nullptr)) {
          events->Error("review_timer", "Could not schedule review checkpoints");
          return nullptr;
        }
        session_unlocked_ = IsSessionUnlocked();
        review_activity_ = std::move(events);
        PublishReviewActivity(IsForeground(hwnd));
        return nullptr;
      },
      [this](const Value*) -> std::unique_ptr<Error> {
        KillTimer(GetHandle(), kReviewActivityTimer);
        review_activity_.reset();
        review_active_ = false;
        return nullptr;
      }));
}

void FlutterWindow::PublishReviewActivity(bool foreground, bool checkpoint) {
  const bool active = foreground && session_unlocked_ && !system_suspended_;
  if (!review_activity_ || (active == review_active_ && !(active && checkpoint))) {
    return;
  }
  const int64_t now = NowMs();
  const int64_t awake = AwakeMs();
  const int64_t awake_delta = awake - last_review_awake_ms_;
  // Recover from a missed suspend notification using the Windows awake clock.
  if (review_active_ && now - last_review_checkpoint_ms_ > awake_delta + 50) {
    SendReviewActivity(false, last_review_checkpoint_ms_ + awake_delta);
  }
  if (active || review_active_) {
    SendReviewActivity(active, now);
  }
  last_review_checkpoint_ms_ = now;
  last_review_awake_ms_ = awake;
}

void FlutterWindow::SendReviewActivity(bool active, int64_t timestamp) {
  review_active_ = active;
  review_activity_->Success(flutter::EncodableValue(flutter::EncodableList{
      flutter::EncodableValue(active), flutter::EncodableValue(timestamp)}));
}

void FlutterWindow::HandleReviewActivityMessage(HWND hwnd, UINT message,
                                               WPARAM wparam) {
  switch (message) {
    case WM_ACTIVATE:
      PublishReviewActivity(LOWORD(wparam) != WA_INACTIVE && IsForeground(hwnd));
      break;
    case WM_SIZE:
      PublishReviewActivity(wparam != SIZE_MINIMIZED && IsForeground(hwnd));
      break;
    case WM_CLOSE:
      PublishReviewActivity(false);
      break;
    case WM_TIMER:
      if (wparam == kReviewActivityTimer) {
        PublishReviewActivity(IsForeground(hwnd), true);
      }
      break;
    case WM_WTSSESSION_CHANGE:
      switch (wparam) {
        case WTS_SESSION_LOCK:
        case WTS_CONSOLE_DISCONNECT:
        case WTS_REMOTE_DISCONNECT:
          session_unlocked_ = false;
          PublishReviewActivity(false);
          break;
        case WTS_SESSION_UNLOCK:
          session_unlocked_ = true;
          PublishReviewActivity(IsForeground(hwnd));
          break;
        case WTS_CONSOLE_CONNECT:
        case WTS_REMOTE_CONNECT:
          session_unlocked_ = IsSessionUnlocked();
          PublishReviewActivity(IsForeground(hwnd));
          break;
      }
      break;
    case WM_POWERBROADCAST:
      if (wparam == PBT_APMSUSPEND) {
        system_suspended_ = true;
        PublishReviewActivity(false);
      } else if (wparam == PBT_APMRESUMEAUTOMATIC ||
                 wparam == PBT_APMRESUMECRITICAL) {
        system_suspended_ = false;
        session_unlocked_ = IsSessionUnlocked();
        PublishReviewActivity(IsForeground(hwnd), true);
      }
      break;
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Update the input queue before Flutter handles reactivation and focus.
  if (message == WM_ACTIVATE && LOWORD(wparam) != WA_INACTIVE) {
    voicex::RefreshKeyboardModifiers();
  }
  HandleReviewActivityMessage(hwnd, message, wparam);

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
