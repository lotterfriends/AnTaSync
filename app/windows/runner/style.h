#ifndef RUNNER_STYLE_H_
#define RUNNER_STYLE_H_

#include <flutter/binary_messenger.h>
#include <windows.h>

// Tells the app what the system looks like. The Dart side is lib/system_style.dart.

void StyleRegister(flutter::BinaryMessenger* messenger, HWND window);

// To be called with every message of the window.
void StyleHandleMessage(UINT message);

#endif  // RUNNER_STYLE_H_
