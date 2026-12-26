#include "style.h"

#include <dwmapi.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <memory>

namespace {

struct Style {
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel;
  HWND window = nullptr;
};

// Lives as long as the process.
Style style;

flutter::EncodableValue ReadStyle(bool dark) {
  const BOOL dark_frame = dark;
  DwmSetWindowAttribute(style.window, DWMWA_USE_IMMERSIVE_DARK_MODE, &dark_frame, sizeof(dark_frame));

  // The colors of the settings of Windows 11, which no function returns.
  flutter::EncodableMap result = {
      {flutter::EncodableValue("window"), flutter::EncodableValue(int64_t{dark ? 0xFF202020 : 0xFFF3F3F3})},
      {flutter::EncodableValue("content"), flutter::EncodableValue(int64_t{dark ? 0xFF272727 : 0xFFFBFBFB})},
      {flutter::EncodableValue("text"), flutter::EncodableValue(int64_t{dark ? 0xFFFFFFFF : 0xFF1B1B1B})},
      {flutter::EncodableValue("border"), flutter::EncodableValue(int64_t{dark ? 0xFF3A3A3A : 0xFFE0E0E0})},
  };
  DWORD abgr = 0;
  DWORD size = sizeof(abgr);
  if (RegGetValue(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\DWM", L"AccentColor", RRF_RT_REG_DWORD, nullptr,
                  &abgr, &size) == ERROR_SUCCESS) {
    const int64_t accent = 0xFF000000 | int64_t{GetRValue(abgr)} << 16 | GetGValue(abgr) << 8 | GetBValue(abgr);
    result[flutter::EncodableValue("accent")] = flutter::EncodableValue(accent);
  }
  return flutter::EncodableValue(result);
}

}  // namespace

void StyleRegister(flutter::BinaryMessenger* messenger, HWND window) {
  style.window = window;
  style.channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "antasync/style", &flutter::StandardMethodCodec::GetInstance());
  style.channel->SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() != "read") {
      result->NotImplemented();
      return;
    }
    const auto* dark = std::get_if<bool>(call.arguments());
    result->Success(ReadStyle(dark != nullptr && *dark));
  });
}

void StyleHandleMessage(UINT message) {
  if (message == WM_DWMCOLORIZATIONCOLORCHANGED && style.channel) style.channel->InvokeMethod("changed", nullptr);
}
