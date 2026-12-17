#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/event_sink.h>
#include <flutter/flutter_view_controller.h>

#include <cstdint>
#include <memory>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void RegisterReviewActivityChannel();
  void HandleReviewActivityMessage(HWND hwnd, UINT message, WPARAM wparam);
  void PublishReviewActivity(bool foreground, bool checkpoint = false);
  void SendReviewActivity(bool active, int64_t timestamp);

  HWND session_notifications_window_ = nullptr;
  HPOWERNOTIFY power_notifications_ = nullptr;
  bool session_unlocked_ = false;
  bool system_suspended_ = false;
  bool review_active_ = false;
  int64_t last_review_checkpoint_ms_ = 0;
  int64_t last_review_awake_ms_ = 0;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> review_activity_;

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
