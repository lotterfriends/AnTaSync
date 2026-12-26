#ifndef RUNNER_TRAY_H_
#define RUNNER_TRAY_H_

#include <flutter/binary_messenger.h>
#include <windows.h>

// The icon in the notification area. The Dart side is lib/desktop.dart.

void TrayRegister(flutter::BinaryMessenger* messenger, HWND window);

// Handles the messages of the icon. Returns false for all others.
bool TrayHandleMessage(UINT message, WPARAM wparam, LPARAM lparam);

// Windows keeps showing the icon of a program that just ends.
void TrayRemove();

#endif  // RUNNER_TRAY_H_
