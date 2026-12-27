#include "tray.h"

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <windowsx.h>

#include <filesystem>
#include <fstream>
#include <iterator>
#include <memory>
#include <string>
#include <vector>

#include "utils.h"

namespace {

constexpr UINT kTrayMessage = WM_APP + 1;
constexpr UINT kIconId = 1;

enum MenuItem : UINT { kOpen = 1, kFolder, kSync, kQuit };

struct Tray {
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  HWND window = nullptr;
  HICON icon = nullptr;
  bool shown = false;
  std::wstring text;
};

// Lives as long as the process.
Tray tray;

// Sent when the taskbar starts again, without any icons.
UINT TaskbarCreated() {
  static const UINT message = RegisterWindowMessage(L"TaskbarCreated");
  return message;
}

HICON LoadTrayIcon(const std::string& name) {
  wchar_t executable[MAX_PATH];
  const DWORD length = GetModuleFileName(nullptr, executable, MAX_PATH);
  if (length == 0 || length == MAX_PATH) return nullptr;
  const auto path = std::filesystem::path(executable).parent_path() / L"data" / L"flutter_assets" / L"assets" /
                    L"tray" / Utf16FromUtf8(name + ".png");
  std::ifstream file(path, std::ios::binary);
  std::vector<char> png{std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>()};
  if (png.empty()) return nullptr;
  // Windows reads PNG images as icons, too.
  return CreateIconFromResourceEx(reinterpret_cast<BYTE*>(png.data()), static_cast<DWORD>(png.size()), TRUE,
                                  0x00030000, GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON),
                                  LR_DEFAULTCOLOR);
}

NOTIFYICONDATA IconData() {
  NOTIFYICONDATA data = {};
  data.cbSize = sizeof(data);
  data.hWnd = tray.window;
  data.uID = kIconId;
  return data;
}

bool ShowIcon() {
  NOTIFYICONDATA data = IconData();
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
  data.uCallbackMessage = kTrayMessage;
  data.hIcon = tray.icon;
  const std::wstring tip = L"AnTaSync: " + tray.text;
  wcsncpy_s(data.szTip, tip.c_str(), _TRUNCATE);
  if (tray.shown && Shell_NotifyIcon(NIM_MODIFY, &data)) return true;
  tray.shown = Shell_NotifyIcon(NIM_ADD, &data);
  if (tray.shown) {
    data.uVersion = NOTIFYICON_VERSION_4;
    Shell_NotifyIcon(NIM_SETVERSION, &data);
  }
  return tray.shown;
}

void OpenWindow() {
  ShowWindow(tray.window, IsIconic(tray.window) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(tray.window);
}

void ShowMenu(int x, int y) {
  HMENU menu = CreatePopupMenu();
  AppendMenu(menu, MF_STRING | MF_GRAYED, 0, tray.text.c_str());
  AppendMenu(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenu(menu, MF_STRING, kOpen, L"Open AnTaSync");
  AppendMenu(menu, MF_STRING, kFolder, L"Open folder");
  AppendMenu(menu, MF_STRING, kSync, L"Sync now");
  AppendMenu(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenu(menu, MF_STRING, kQuit, L"Quit");
  SetMenuDefaultItem(menu, kOpen, FALSE);
  // Without this the menu would stay open after a click somewhere else.
  SetForegroundWindow(tray.window);
  const UINT align = GetSystemMetrics(SM_MENUDROPALIGNMENT) != 0 ? TPM_RIGHTALIGN : TPM_LEFTALIGN;
  const UINT item =
      TrackPopupMenuEx(menu, align | TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, x, y, tray.window, nullptr);
  DestroyMenu(menu);

  const char* action = nullptr;
  switch (item) {
    case kOpen:
      OpenWindow();
      return;
    case kFolder:
      action = "folder";
      break;
    case kSync:
      action = "sync";
      break;
    case kQuit:
      action = "quit";
      break;
    default:
      return;
  }
  tray.channel->InvokeMethod("menu", std::make_unique<flutter::EncodableValue>(action));
}

std::string StringArgument(const flutter::EncodableMap& arguments, const char* key) {
  const auto entry = arguments.find(flutter::EncodableValue(key));
  if (entry == arguments.end()) return "";
  const auto* value = std::get_if<std::string>(&entry->second);
  return value != nullptr ? *value : "";
}

void OnMethodCall(const flutter::MethodCall<flutter::EncodableValue>& call,
                  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() == "removeTray") {
    TrayRemove();
    result->Success();
    return;
  }
  if (call.method_name() == "showWindow") {
    OpenWindow();
    result->Success();
    return;
  }
  const auto* arguments = std::get_if<flutter::EncodableMap>(call.arguments());
  if (call.method_name() != "setTray" || arguments == nullptr) {
    result->NotImplemented();
    return;
  }
  HICON old = tray.icon;
  if (HICON icon = LoadTrayIcon(StringArgument(*arguments, "icon"))) tray.icon = icon;
  tray.text = Utf16FromUtf8(StringArgument(*arguments, "text"));
  // Tells the Dart side whether there is an icon.
  result->Success(flutter::EncodableValue(tray.icon != nullptr && ShowIcon()));
  if (old != nullptr && old != tray.icon) DestroyIcon(old);
}

}  // namespace

void TrayRegister(flutter::BinaryMessenger* messenger, HWND window) {
  tray.window = window;
  tray.channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "antasync/desktop", &flutter::StandardMethodCodec::GetInstance());
  tray.channel->SetMethodCallHandler(OnMethodCall);
}

bool TrayHandleMessage(UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == TaskbarCreated()) {
    tray.shown = false;
    if (tray.icon != nullptr) ShowIcon();
    return true;
  }
  if (message != kTrayMessage) return false;
  switch (LOWORD(lparam)) {
    case NIN_SELECT:
    case NIN_KEYSELECT:
      OpenWindow();
      break;
    case WM_CONTEXTMENU:
      ShowMenu(GET_X_LPARAM(wparam), GET_Y_LPARAM(wparam));
      break;
  }
  return true;
}

void TrayRemove() {
  if (!tray.shown) return;
  NOTIFYICONDATA data = IconData();
  Shell_NotifyIcon(NIM_DELETE, &data);
  tray.shown = false;
}
