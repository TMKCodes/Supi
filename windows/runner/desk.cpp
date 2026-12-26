#include "desk.h"

#include <windowsx.h>

#include "resource.h"

#ifndef WDA_EXCLUDEFROMCAPTURE
#define WDA_EXCLUDEFROMCAPTURE 0x00000011
#endif

namespace {

constexpr UINT kIconMessage = WM_APP + 1;
constexpr UINT kOpen = 1, kQuit = 2;

using flutter::EncodableMap;
using flutter::EncodableValue;

std::wstring Wide(const std::string& text) {
  if (text.empty()) return L"";
  const int size = ::MultiByteToWideChar(
      CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
  std::wstring wide(size, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, text.data(),
                        static_cast<int>(text.size()), wide.data(), size);
  return wide;
}

template <size_t n>
void Fill(wchar_t (&to)[n], const std::wstring& from) {
  size_t length = from.size() < n - 1 ? from.size() : n - 1;
  // Not between the two halves of an emoji.
  if (length < from.size() && length > 0 && IS_HIGH_SURROGATE(from[length - 1]))
    length--;
  from.copy(to, length);
  to[length] = L'\0';
}

std::string Text(const EncodableMap& map, const char* key) {
  const auto it = map.find(EncodableValue(key));
  if (it == map.end()) return "";
  const auto* text = std::get_if<std::string>(&it->second);
  return text ? *text : "";
}

}  // namespace

UINT Desk::ShowMessage() {
  static const UINT message = ::RegisterWindowMessageW(L"chat.burrow.burrow.show");
  return message;
}

Desk::Desk(HWND window, flutter::FlutterEngine* engine)
    : window_(window),
      icon_(::LoadIconW(::GetModuleHandleW(nullptr),
                        MAKEINTRESOURCEW(IDI_APP_ICON))),
      taskbar_created_(::RegisterWindowMessageW(L"TaskbarCreated")),
      channel_(std::make_unique<flutter::MethodChannel<EncodableValue>>(
          engine->messenger(), "burrow/system",
          &flutter::StandardMethodCodec::GetInstance())) {
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    Call(call, *result);
  });
}

Desk::~Desk() {
  auto data = Icon();
  if (background_) ::Shell_NotifyIconW(NIM_DELETE, &data);
}

void Desk::Call(const flutter::MethodCall<EncodableValue>& call,
                flutter::MethodResult<EncodableValue>& result) {
  const auto& name = call.method_name();
  const auto* arg = call.arguments();
  const auto* yes = arg ? std::get_if<bool>(arg) : nullptr;
  const auto* text = arg ? std::get_if<std::string>(arg) : nullptr;
  const auto* map = arg ? std::get_if<EncodableMap>(arg) : nullptr;
  if (name == "secure" && yes) {
    // Windows before 2020 only knows how to show black instead.
    if (!::SetWindowDisplayAffinity(window_,
                                    *yes ? WDA_EXCLUDEFROMCAPTURE : WDA_NONE)) {
      ::SetWindowDisplayAffinity(window_, WDA_MONITOR);
    }
  } else if (name == "background" && yes) {
    SetBackground(*yes);
  } else if (name == "post" && map) {
    Post(Text(*map, "id"), Text(*map, "title"), Text(*map, "text"));
  } else if (name == "cancel" && text) {
    if (*text == posted_) Post("", "", "");
  } else if (name == "show") {
    Front();
  } else if (name == "quit") {
    result.Success();
    ::PostMessageW(window_, WM_COMMAND, kQuit, 0);
    return;
  } else {
    return result.NotImplemented();
  }
  result.Success();
}

NOTIFYICONDATAW Desk::Icon() const {
  NOTIFYICONDATAW data = {};
  data.cbSize = sizeof(data);
  data.hWnd = window_;
  data.uID = 1;
  return data;
}

void Desk::SetBackground(bool on) {
  auto data = Icon();
  if (background_) ::Shell_NotifyIconW(NIM_DELETE, &data);
  background_ = false;
  if (!on) {
    // Without the icon there would be no way back to a hidden window.
    if (::IsWindow(window_) && !::IsWindowVisible(window_)) {
      ::ShowWindow(window_, SW_SHOWNOACTIVATE);
    }
    return;
  }
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
  data.uCallbackMessage = kIconMessage;
  data.hIcon = icon_;
  Fill(data.szTip, L"Supi");
  if (!::Shell_NotifyIconW(NIM_ADD, &data)) return;
  background_ = true;
  data.uVersion = NOTIFYICON_VERSION_4;
  ::Shell_NotifyIconW(NIM_SETVERSION, &data);
}

void Desk::Post(const std::string& id, const std::string& title,
                const std::string& text) {
  posted_ = id;
  if (!background_) return;
  auto data = Icon();
  data.uFlags = NIF_INFO | NIF_SHOWTIP;
  data.dwInfoFlags = NIIF_USER | NIIF_LARGE_ICON;
  data.hBalloonIcon = icon_;
  Fill(data.szInfoTitle, Wide(title));
  // Without a text, this takes away the one that is showing.
  Fill(data.szInfo, Wide(text));
  ::Shell_NotifyIconW(NIM_MODIFY, &data);
}

void Desk::Front() {
  ::ShowWindow(window_, ::IsIconic(window_) ? SW_RESTORE : SW_SHOW);
  if (::SetForegroundWindow(window_)) return;
  // Windows lets no program jump in front of the one in use.
  FLASHWINFO flash = {sizeof(flash), window_, FLASHW_ALL | FLASHW_TIMERNOFG, 0,
                      0};
  ::FlashWindowEx(&flash);
}

void Desk::Menu() {
  POINT at;
  ::GetCursorPos(&at);
  HMENU menu = ::CreatePopupMenu();
  ::AppendMenuW(menu, MF_STRING, kOpen, L"Open Supi");
  ::AppendMenuW(menu, MF_STRING, kQuit, L"Quit");
  ::SetMenuDefaultItem(menu, kOpen, FALSE);
  // Otherwise the menu would stay when the user clicks elsewhere.
  ::SetForegroundWindow(window_);
  ::TrackPopupMenu(menu, TPM_RIGHTBUTTON, at.x, at.y, 0, window_, nullptr);
  ::DestroyMenu(menu);
}

std::optional<LRESULT> Desk::Handle(UINT message, WPARAM wparam,
                                    LPARAM lparam) {
  if (message == ShowMessage()) {
    Front();
    return 0;
  }
  // Explorer started again and forgot all icons.
  if (message == taskbar_created_ && background_) {
    background_ = false;
    SetBackground(true);
    return std::nullopt;
  }
  switch (message) {
    case WM_CLOSE:
      if (!background_) return std::nullopt;
      ::ShowWindow(window_, SW_HIDE);
      return 0;
    case WM_COMMAND:
      if (LOWORD(wparam) == kOpen) Front();
      else if (LOWORD(wparam) == kQuit) ::DestroyWindow(window_);
      else return std::nullopt;
      return 0;
    case kIconMessage:
      switch (LOWORD(lparam)) {
        case NIN_SELECT:
        case NIN_KEYSELECT:
          Front();
          break;
        case WM_CONTEXTMENU:
          Menu();
          break;
        case NIN_BALLOONUSERCLICK:
          Front();
          if (!posted_.empty()) {
            channel_->InvokeMethod(
                "open", std::make_unique<EncodableValue>(posted_));
          }
          break;
      }
      return 0;
  }
  return std::nullopt;
}
