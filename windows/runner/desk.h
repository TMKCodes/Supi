#ifndef RUNNER_DESK_H_
#define RUNNER_DESK_H_

#include <flutter/flutter_engine.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <shellapi.h>

#include <memory>
#include <optional>
#include <string>

// The Windows side of lib/platform.dart, lib/notify.dart and lib/desk.dart: the
// icon beside the clock, its notifications, and what closing the window means.
class Desk {
 public:
  Desk(HWND window, flutter::FlutterEngine* engine);
  ~Desk();

  // Another start of Supi sends this to the window that is already there.
  static UINT ShowMessage();

  // Returns a value when the message is dealt with.
  std::optional<LRESULT> Handle(UINT message, WPARAM wparam, LPARAM lparam);

 private:
  void Call(const flutter::MethodCall<flutter::EncodableValue>& call,
            flutter::MethodResult<flutter::EncodableValue>& result);
  void SetBackground(bool on);
  void Post(const std::string& id, const std::string& title,
            const std::string& text);
  void Front();
  void Menu();
  NOTIFYICONDATAW Icon() const;

  HWND window_;
  HICON icon_;
  UINT taskbar_created_;
  bool background_ = false;
  // The chat in the notification that is showing.
  std::string posted_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_DESK_H_
