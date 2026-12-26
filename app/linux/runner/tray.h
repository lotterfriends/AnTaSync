#ifndef RUNNER_TRAY_H_
#define RUNNER_TRAY_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Connects the "antasync/desktop" channel, which lets the Dart side show a tray icon and bring the
// window to the front. The icon is drawn by the desktop through libayatana-appindicator, which is
// loaded at run time: without it the app works, only without the icon.
void tray_register(FlBinaryMessenger* messenger, GtkWindow* window);

#endif  // RUNNER_TRAY_H_
