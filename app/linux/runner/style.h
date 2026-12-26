#ifndef RUNNER_STYLE_H_
#define RUNNER_STYLE_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Connects the "antasync/style" channel, which tells the Dart side the colors and the font of the
// desktop, and switches the title bar and the GTK dialogs between light and dark.
void style_register(FlBinaryMessenger* messenger, GtkWindow* window);

#endif  // RUNNER_STYLE_H_
