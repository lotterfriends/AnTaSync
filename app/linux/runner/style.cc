#include "style.h"

#include <cmath>

namespace {

constexpr char kPortal[] = "org.freedesktop.portal.Desktop";
constexpr char kPortalPath[] = "/org/freedesktop/portal/desktop";
constexpr char kPortalSettings[] = "org.freedesktop.portal.Settings";
constexpr char kAppearance[] = "org.freedesktop.appearance";
constexpr char kAccentColor[] = "accent-color";

struct Style {
  FlMethodChannel* channel = nullptr;
  GtkWindow* window = nullptr;
  // The accent color chosen in the desktop settings. The GTK 3 theme does not always follow it.
  bool has_accent = false;
  GdkRGBA accent = {};
};

// Lives as long as the process.
Style style;

void notify_changed() {
  fl_method_channel_invoke_method(style.channel, "changed", nullptr, nullptr, nullptr, nullptr);
}

int64_t to_argb(const GdkRGBA& color) {
  auto channel = [](double value) { return static_cast<int64_t>(std::lround(CLAMP(value, 0.0, 1.0) * 255)); };
  return channel(color.alpha) << 24 | channel(color.red) << 16 | channel(color.green) << 8 | channel(color.blue);
}

// Takes the accent color out of a variant, which the portal wraps once or twice.
void set_accent(GVariant* value) {
  g_autoptr(GVariant) inner = g_variant_ref(value);
  while (g_variant_is_of_type(inner, G_VARIANT_TYPE_VARIANT)) {
    GVariant* next = g_variant_get_variant(inner);
    g_variant_unref(inner);
    inner = next;
  }
  if (!g_variant_is_of_type(inner, G_VARIANT_TYPE("(ddd)"))) return;
  GdkRGBA color = {0, 0, 0, 1};
  g_variant_get(inner, "(ddd)", &color.red, &color.green, &color.blue);
  // Values out of range mean that no color is set.
  auto valid = [](double part) { return part >= 0 && part <= 1; };
  style.has_accent = valid(color.red) && valid(color.green) && valid(color.blue);
  style.accent = color;
  notify_changed();
}

void on_accent_read(GObject* source, GAsyncResult* result, gpointer user_data) {
  // Fails where the desktop has no accent color. The theme decides then.
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, nullptr);
  if (reply == nullptr) return;
  g_autoptr(GVariant) value = g_variant_get_child_value(reply, 0);
  set_accent(value);
}

void on_portal_setting_changed(GDBusConnection* connection, const gchar* sender, const gchar* path,
                               const gchar* interface, const gchar* signal, GVariant* parameters,
                               gpointer user_data) {
  if (!g_variant_is_of_type(parameters, G_VARIANT_TYPE("(ssv)"))) return;
  const gchar* key = nullptr;
  g_autoptr(GVariant) value = nullptr;
  g_variant_get(parameters, "(&s&sv)", nullptr, &key, &value);
  if (g_strcmp0(key, kAccentColor) == 0) set_accent(value);
}

void add_color(FlValue* result, const gchar* key, const gchar* name) {
  GdkRGBA color;
  if (gtk_style_context_lookup_color(gtk_widget_get_style_context(GTK_WIDGET(style.window)), name, &color)) {
    fl_value_set_string_take(result, key, fl_value_new_int(to_argb(color)));
  }
}

FlValue* read_style(bool dark) {
  GtkSettings* settings = gtk_settings_get_default();
  gboolean was_dark = FALSE;
  g_object_get(settings, "gtk-application-prefer-dark-theme", &was_dark, nullptr);
  if (was_dark != static_cast<gboolean>(dark)) {
    g_object_set(settings, "gtk-application-prefer-dark-theme", static_cast<gboolean>(dark), nullptr);
  }

  FlValue* result = fl_value_new_map();
  add_color(result, "window", "theme_bg_color");
  add_color(result, "content", "theme_base_color");
  add_color(result, "text", "theme_text_color");
  add_color(result, "border", "borders");
  add_color(result, "accent", "theme_selected_bg_color");
  if (style.has_accent) fl_value_set_string_take(result, "accent", fl_value_new_int(to_argb(style.accent)));

  g_autofree gchar* font_name = nullptr;
  g_object_get(settings, "gtk-font-name", &font_name, nullptr);
  if (font_name != nullptr) {
    PangoFontDescription* font = pango_font_description_from_string(font_name);
    const gchar* family = pango_font_description_get_family(font);
    if (family != nullptr) fl_value_set_string_take(result, "font", fl_value_new_string(family));
    double size = static_cast<double>(pango_font_description_get_size(font)) / PANGO_SCALE;
    if (!pango_font_description_get_size_is_absolute(font)) size *= 96.0 / 72.0;
    if (size > 0) fl_value_set_string_take(result, "fontSize", fl_value_new_float(size));
    pango_font_description_free(font);
  }
  return result;
}

void on_method_call(FlMethodChannel* channel, FlMethodCall* call, gpointer user_data) {
  FlValue* dark = fl_method_call_get_args(call);
  if (g_strcmp0(fl_method_call_get_name(call), "read") != 0 || fl_value_get_type(dark) != FL_VALUE_TYPE_BOOL) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  g_autoptr(FlValue) result = read_style(fl_value_get_bool(dark));
  fl_method_call_respond_success(call, result, nullptr);
}

}  // namespace

void style_register(FlBinaryMessenger* messenger, GtkWindow* window) {
  style.window = window;
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  style.channel = fl_method_channel_new(messenger, "antasync/style", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(style.channel, on_method_call, nullptr, nullptr);

  GtkSettings* settings = gtk_settings_get_default();
  g_signal_connect(settings, "notify::gtk-theme-name", G_CALLBACK(notify_changed), nullptr);
  g_signal_connect(settings, "notify::gtk-font-name", G_CALLBACK(notify_changed), nullptr);

  GDBusConnection* bus = g_application_get_dbus_connection(g_application_get_default());
  if (bus == nullptr) return;
  g_dbus_connection_signal_subscribe(bus, kPortal, kPortalSettings, "SettingChanged", kPortalPath, kAppearance,
                                     G_DBUS_SIGNAL_FLAGS_NONE, on_portal_setting_changed, nullptr, nullptr);
  g_dbus_connection_call(bus, kPortal, kPortalPath, kPortalSettings, "ReadOne",
                         g_variant_new("(ss)", kAppearance, kAccentColor), G_VARIANT_TYPE("(v)"),
                         G_DBUS_CALL_FLAGS_NONE, -1, nullptr, on_accent_read, nullptr);
}
