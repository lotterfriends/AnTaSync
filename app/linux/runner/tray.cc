#include "tray.h"

#include <gmodule.h>

#include <initializer_list>

namespace {

// The part of the libayatana-appindicator3 API that is used here.
constexpr int kCategoryApplicationStatus = 0;
constexpr int kStatusActive = 1;
using IndicatorNew = gpointer (*)(const gchar* id, const gchar* icon, int category);
using IndicatorSetStatus = void (*)(gpointer indicator, int status);
using IndicatorSetMenu = void (*)(gpointer indicator, GtkMenu* menu);
using IndicatorSetIconThemePath = void (*)(gpointer indicator, const gchar* path);
using IndicatorSetIcon = void (*)(gpointer indicator, const gchar* icon, const gchar* description);
using IndicatorSetTitle = void (*)(gpointer indicator, const gchar* title);

struct Tray {
  FlMethodChannel* channel = nullptr;
  GtkWindow* window = nullptr;
  gpointer indicator = nullptr;
  GtkWidget* status_item = nullptr;
  IndicatorSetIcon set_icon = nullptr;
  IndicatorSetTitle set_title = nullptr;
};

// Lives as long as the process.
Tray tray;

template <typename T>
bool load(GModule* module, const char* name, T* function) {
  return g_module_symbol(module, name, reinterpret_cast<gpointer*>(function));
}

void on_item_activated(GtkMenuItem* item, gpointer action) {
  const gchar* name = static_cast<const gchar*>(action);
  if (g_strcmp0(name, "open") == 0) {
    gtk_window_present(tray.window);
    return;
  }
  g_autoptr(FlValue) argument = fl_value_new_string(name);
  fl_method_channel_invoke_method(tray.channel, "menu", argument, nullptr, nullptr, nullptr);
}

void add_item(GtkWidget* menu, const gchar* label, const gchar* action) {
  GtkWidget* item = gtk_menu_item_new_with_label(label);
  g_signal_connect(item, "activate", G_CALLBACK(on_item_activated), const_cast<gchar*>(action));
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), item);
}

// The library from the system, or else the one that some packages bring along, see packaging/linux/build.sh.
GModule* open_library(const gchar* directory) {
  for (const gchar* library : {"libayatana-appindicator3.so.1", "libappindicator3.so.1"}) {
    GModule* module = g_module_open(library, G_MODULE_BIND_LAZY);
    if (module != nullptr) return module;
  }
  GModule* module = nullptr;
  // Each one finds those it needs already loaded.
  for (const gchar* library : {"libdbusmenu-glib.so.4", "libdbusmenu-gtk3.so.4", "libayatana-ido3-0.4.so.0",
                               "libayatana-indicator3.so.7", "libayatana-appindicator3.so.1"}) {
    g_autofree gchar* path = g_build_filename(directory, "lib", "tray", library, nullptr);
    module = g_module_open(path, G_MODULE_BIND_LAZY);
  }
  return module;
}

void create_indicator() {
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  g_autofree gchar* directory = g_path_get_dirname(executable != nullptr ? executable : ".");
  GModule* module = open_library(directory);
  if (module == nullptr) return;

  IndicatorNew indicator_new = nullptr;
  IndicatorSetStatus set_status = nullptr;
  IndicatorSetMenu set_menu = nullptr;
  IndicatorSetIconThemePath set_icon_theme_path = nullptr;
  if (!load(module, "app_indicator_new", &indicator_new) ||
      !load(module, "app_indicator_set_status", &set_status) ||
      !load(module, "app_indicator_set_menu", &set_menu) ||
      !load(module, "app_indicator_set_icon_theme_path", &set_icon_theme_path) ||
      !load(module, "app_indicator_set_icon_full", &tray.set_icon) ||
      !load(module, "app_indicator_set_title", &tray.set_title)) {
    g_module_close(module);
    return;
  }

  GtkWidget* menu = gtk_menu_new();
  tray.status_item = gtk_menu_item_new_with_label("");
  gtk_widget_set_sensitive(tray.status_item, FALSE);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), tray.status_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), gtk_separator_menu_item_new());
  add_item(menu, "Open AnTaSync", "open");
  add_item(menu, "Open folder", "folder");
  add_item(menu, "Sync now", "sync");
  gtk_menu_shell_append(GTK_MENU_SHELL(menu), gtk_separator_menu_item_new());
  add_item(menu, "Quit", "quit");
  gtk_widget_show_all(menu);

  g_autofree gchar* icons = g_build_filename(directory, "data", "flutter_assets", "assets", "tray", nullptr);
  tray.indicator = indicator_new(APPLICATION_ID, "antasync-syncing", kCategoryApplicationStatus);
  set_icon_theme_path(tray.indicator, icons);
  tray.set_title(tray.indicator, "AnTaSync");
  set_menu(tray.indicator, GTK_MENU(menu));
  set_status(tray.indicator, kStatusActive);
}

const gchar* string_argument(FlValue* arguments, const gchar* key) {
  FlValue* value = fl_value_lookup_string(arguments, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING ? fl_value_get_string(value) : "";
}

void on_method_call(FlMethodChannel* channel, FlMethodCall* call, gpointer user_data) {
  const gchar* method = fl_method_call_get_name(call);
  if (g_strcmp0(method, "showWindow") == 0) {
    gtk_window_present(tray.window);
    fl_method_call_respond_success(call, nullptr, nullptr);
    return;
  }
  if (g_strcmp0(method, "setTray") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  FlValue* arguments = fl_method_call_get_args(call);
  if (tray.indicator == nullptr) create_indicator();
  if (tray.indicator != nullptr) {
    const gchar* text = string_argument(arguments, "text");
    tray.set_icon(tray.indicator, string_argument(arguments, "icon"), text);
    gtk_menu_item_set_label(GTK_MENU_ITEM(tray.status_item), text);
  }
  // Tells the Dart side whether there is an icon.
  g_autoptr(FlValue) result = fl_value_new_bool(tray.indicator != nullptr);
  fl_method_call_respond_success(call, result, nullptr);
}

}  // namespace

void tray_register(FlBinaryMessenger* messenger, GtkWindow* window) {
  tray.window = window;
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  tray.channel = fl_method_channel_new(messenger, "antasync/desktop", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(tray.channel, on_method_call, nullptr, nullptr);
}
