#include "desk.h"

#include <map>
#include <string>

namespace {

constexpr char kName[] = "org.freedesktop.Notifications";
constexpr char kPath[] = "/org/freedesktop/Notifications";

// There is one window, so there is one of these.
struct {
  GtkWindow* window;
  FlMethodChannel* channel;
  GDBusConnection* bus;
  bool background;
  bool hidden;
  // Which notification belongs to which chat.
  std::map<std::string, guint32> shown;
} desk;

void forget(guint32 id) {
  for (auto it = desk.shown.begin(); it != desk.shown.end(); ++it) {
    if (it->second != id) continue;
    desk.shown.erase(it);
    return;
  }
}

void posted_cb(GObject* bus, GAsyncResult* result, gpointer data) {
  g_autofree gchar* chat = static_cast<gchar*>(data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply =
      g_dbus_connection_call_finish(G_DBUS_CONNECTION(bus), result, &error);
  if (reply == nullptr) {
    g_warning("No notification: %s", error->message);
    return;
  }
  guint32 id = 0;
  g_variant_get(reply, "(u)", &id);
  desk.shown[chat] = id;
}

void post(const gchar* chat, const gchar* title, const gchar* text) {
  if (desk.bus == nullptr) return;
  const auto old = desk.shown.find(chat);
  // Some systems read the text as markup.
  g_autofree gchar* plain = g_markup_escape_text(text, -1);
  GVariantBuilder actions, hints;
  g_variant_builder_init(&actions, G_VARIANT_TYPE("as"));
  g_variant_builder_add(&actions, "s", "default");
  g_variant_builder_add(&actions, "s", "Open");
  g_variant_builder_init(&hints, G_VARIANT_TYPE("a{sv}"));
  g_variant_builder_add(&hints, "{sv}", "desktop-entry",
                        g_variant_new_string(APPLICATION_ID));
  g_dbus_connection_call(
      desk.bus, kName, kPath, kName, "Notify",
      g_variant_new("(susssasa{sv}i)", "Supi",
                    old == desk.shown.end() ? 0 : old->second, APPLICATION_ID,
                    title, plain, &actions, &hints, -1),
      G_VARIANT_TYPE("(u)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr, posted_cb,
      g_strdup(chat));
}

void cancel(const gchar* chat) {
  const auto it = desk.shown.find(chat);
  if (desk.bus == nullptr || it == desk.shown.end()) return;
  g_dbus_connection_call(desk.bus, kName, kPath, kName, "CloseNotification",
                         g_variant_new("(u)", it->second), nullptr,
                         G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr, nullptr);
  desk.shown.erase(it);
}

void signal_cb(GDBusConnection*, const gchar*, const gchar*, const gchar*,
               const gchar* signal, GVariant* values, gpointer) {
  guint32 id = 0;
  if (g_strcmp0(signal, "NotificationClosed") == 0 &&
      g_variant_is_of_type(values, G_VARIANT_TYPE("(uu)"))) {
    g_variant_get(values, "(uu)", &id, nullptr);
    forget(id);
    return;
  }
  if (g_strcmp0(signal, "ActionInvoked") != 0 ||
      !g_variant_is_of_type(values, G_VARIANT_TYPE("(us)"))) {
    return;
  }
  g_variant_get(values, "(u&s)", &id, nullptr);
  // Other programs' notifications are announced here too.
  for (const auto& entry : desk.shown) {
    if (entry.second != id) continue;
    gtk_window_present(desk.window);
    g_autoptr(FlValue) value = fl_value_new_string(entry.first.c_str());
    fl_method_channel_invoke_method(desk.channel, "open", value, nullptr,
                                    nullptr, nullptr);
    return;
  }
}

const gchar* text_of(FlValue* map, const gchar* key) {
  FlValue* value = fl_value_lookup_string(map, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : "";
}

gboolean quit_cb(gpointer) {
  gtk_widget_destroy(GTK_WIDGET(desk.window));
  return G_SOURCE_REMOVE;
}

void method_cb(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const gchar* name = fl_method_call_get_name(call);
  FlValue* arg = fl_method_call_get_args(call);
  const FlValueType type =
      arg == nullptr ? FL_VALUE_TYPE_NULL : fl_value_get_type(arg);
  bool known = true;
  if (g_strcmp0(name, "background") == 0 && type == FL_VALUE_TYPE_BOOL) {
    desk.background = fl_value_get_bool(arg);
    // A hidden window would now be lost.
    if (!desk.background && desk.hidden &&
        !gtk_widget_get_visible(GTK_WIDGET(desk.window))) {
      gtk_window_present(desk.window);
      desk.hidden = false;
    }
  } else if (g_strcmp0(name, "post") == 0 && type == FL_VALUE_TYPE_MAP) {
    post(text_of(arg, "id"), text_of(arg, "title"), text_of(arg, "text"));
  } else if (g_strcmp0(name, "cancel") == 0 && type == FL_VALUE_TYPE_STRING) {
    cancel(fl_value_get_string(arg));
  } else if (g_strcmp0(name, "show") == 0) {
    gtk_window_present(desk.window);
  } else if (g_strcmp0(name, "quit") == 0) {
    // After this answer has gone out.
    g_idle_add(quit_cb, nullptr);
  } else {
    known = false;
  }
  g_autoptr(FlMethodResponse) response =
      known ? FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr))
            : FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  fl_method_call_respond(call, response, nullptr);
}

gboolean delete_cb(GtkWidget* window, GdkEvent*, gpointer) {
  if (!desk.background) return FALSE;
  desk.hidden = true;
  gtk_widget_hide(window);
  return TRUE;
}

}  // namespace

void desk_start(GtkWindow* window, FlView* view) {
  desk.window = window;
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  desk.channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "burrow/system",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(desk.channel, method_cb, nullptr,
                                            nullptr);
  g_signal_connect(window, "delete-event", G_CALLBACK(delete_cb), nullptr);
  desk.bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (desk.bus != nullptr) {
    g_dbus_connection_signal_subscribe(
        desk.bus, kName, kName, nullptr, kPath, nullptr,
        G_DBUS_SIGNAL_FLAGS_NONE, signal_cb, nullptr, nullptr);
  }
}
