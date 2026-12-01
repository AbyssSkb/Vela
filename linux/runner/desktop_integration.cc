#include "desktop_integration.h"

#include <libayatana-appindicator/app-indicator.h>
#include <libnotify/notify.h>
#include <glib/gstdio.h>

#include <cerrno>
#include <cstdint>
#include <cstring>
#include <memory>
#include <string>

#include "clipboard_files.h"
#include "clipboard_image.h"
#include "desktop_entry.h"
#include "updater.h"
#include "../../shared/desktop/tray_activity.h"
#include "../../shared/desktop/shutdown_request.h"

namespace {

constexpr char kDesktopIntegrationKey[] = "vela-desktop";

struct ShutdownReply {
  ShutdownReply(GtkApplication* app, unsigned generation) : generation(generation) {
    g_weak_ref_init(&application, G_OBJECT(app));
  }
  ~ShutdownReply() { g_weak_ref_clear(&application); }
  GWeakRef application;
  unsigned generation;
};

class DesktopIntegration {
 public:
  DesktopIntegration(FlBinaryMessenger* messenger, GtkApplication* application,
                     GtkWindow* window)
      : application_(application), window_(window) {
    g_object_add_weak_pointer(G_OBJECT(window_),
                              reinterpret_cast<gpointer*>(&window_));
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    background_ = fl_method_channel_new(messenger, "vela/background",
                                        FL_METHOD_CODEC(codec));
    files_ = fl_method_channel_new(messenger, "vela/files", FL_METHOD_CODEC(codec));
    clipboard_ = fl_method_channel_new(messenger, "vela/clipboard",
                                       FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(background_, HandleBackground,
                                              this, nullptr);
    fl_method_channel_set_method_call_handler(files_, HandleFiles, this, nullptr);
    fl_method_channel_set_method_call_handler(clipboard_, HandleClipboard,
                                              this, nullptr);

    indicator_ = app_indicator_new(APPLICATION_ID, APPLICATION_ID,
                                   APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
    g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
    if (executable != nullptr) {
      g_autofree gchar* directory = g_path_get_dirname(executable);
      g_autofree gchar* icons = g_build_filename(directory, "data", "tray", nullptr);
      app_indicator_set_icon_theme_path(indicator_, icons);
    }
    app_indicator_set_title(indicator_, "Vela");
    auto* menu = gtk_menu_new();
    show_item_ = gtk_menu_item_new_with_label("Open Vela");
    quit_item_ = gtk_menu_item_new_with_label("Quit");
    gtk_menu_shell_append(GTK_MENU_SHELL(menu), show_item_);
    gtk_menu_shell_append(GTK_MENU_SHELL(menu), quit_item_);
    g_signal_connect_swapped(show_item_, "activate", G_CALLBACK(Show), this);
    g_signal_connect_swapped(quit_item_, "activate", G_CALLBACK(Quit), this);
    gtk_widget_show_all(menu);
    app_indicator_set_menu(indicator_, GTK_MENU(menu));
    app_indicator_set_status(indicator_, APP_INDICATOR_STATUS_ACTIVE);
    g_signal_connect(indicator_, "connection-changed",
                     G_CALLBACK(IndicatorConnectionChanged), this);

    g_signal_connect(window_, "delete-event", G_CALLBACK(DeleteWindow), this);
    g_signal_connect(window_, "map-event", G_CALLBACK(WindowMapped), this);
    g_signal_connect(window_, "unmap-event", G_CALLBACK(WindowUnmapped), this);
    g_signal_connect(window_, "focus-in-event", G_CALLBACK(WindowFocused), this);
    network_ = G_NETWORK_MONITOR(g_object_ref(g_network_monitor_get_default()));
    g_signal_connect(network_, "network-changed", G_CALLBACK(NetworkChanged),
                     this);
    system_bus_ = g_bus_get_sync(G_BUS_TYPE_SYSTEM, nullptr, nullptr);
    if (system_bus_ != nullptr) {
      sleep_subscription_ = g_dbus_connection_signal_subscribe(
          system_bus_, "org.freedesktop.login1", "org.freedesktop.login1.Manager",
          "PrepareForSleep", "/org/freedesktop/login1", nullptr,
          G_DBUS_SIGNAL_FLAGS_NONE, PrepareForSleep, this, nullptr);
      shutdown_subscription_ = g_dbus_connection_signal_subscribe(
          system_bus_, "org.freedesktop.login1", "org.freedesktop.login1.Manager",
          "PrepareForShutdown", "/org/freedesktop/login1", nullptr,
          G_DBUS_SIGNAL_FLAGS_NONE, PrepareForShutdown, this, nullptr);
    }
    g_signal_connect(application_, "query-end", G_CALLBACK(QueryEnd), this);
    notify_init("Vela");
  }

  ~DesktopIntegration() {
    fl_method_channel_set_method_call_handler(background_, nullptr, nullptr,
                                              nullptr);
    fl_method_channel_set_method_call_handler(files_, nullptr, nullptr, nullptr);
    fl_method_channel_set_method_call_handler(clipboard_, nullptr, nullptr,
                                              nullptr);
    if (sleep_subscription_ != 0) {
      g_dbus_connection_signal_unsubscribe(system_bus_, sleep_subscription_);
    }
    if (shutdown_subscription_ != 0) {
      g_dbus_connection_signal_unsubscribe(system_bus_, shutdown_subscription_);
    }
    if (shutdown_timeout_ != 0) g_source_remove(shutdown_timeout_);
    g_signal_handlers_disconnect_by_data(application_, this);
    if (window_ != nullptr) {
      g_signal_handlers_disconnect_by_data(window_, this);
      g_object_remove_weak_pointer(G_OBJECT(window_),
                                   reinterpret_cast<gpointer*>(&window_));
    }
    g_signal_handlers_disconnect_by_data(network_, this);
    g_signal_handlers_disconnect_by_data(indicator_, this);
    ClearOffer();
    g_clear_object(&system_bus_);
    g_clear_object(&network_);
    g_clear_object(&indicator_);
    g_clear_object(&background_);
    g_clear_object(&files_);
    g_clear_object(&clipboard_);
  }

 private:
  GtkApplication* application_;
  GtkWindow* window_;
  FlMethodChannel* background_ = nullptr;
  FlMethodChannel* files_ = nullptr;
  FlMethodChannel* clipboard_ = nullptr;
  AppIndicator* indicator_ = nullptr;
  GtkWidget* show_item_ = nullptr;
  GtkWidget* quit_item_ = nullptr;
  NotifyNotification* offer_ = nullptr;
  GNetworkMonitor* network_ = nullptr;
  GDBusConnection* system_bus_ = nullptr;
  guint sleep_subscription_ = 0;
  guint shutdown_subscription_ = 0;
  guint shutdown_timeout_ = 0;
  bool background_enabled_ = true;
  vela::ShutdownRequest shutdown_;
  vela::TrayActivity activity_;
  std::string node_status_ = "Starting";
  std::string incoming_label_ = "Incoming transfer";
  std::string transferring_label_ = "Transferring";
  std::string completed_label_ = "Transfer complete";

  void UpdateIndicator() {
    const char* icon = APPLICATION_ID;
    const std::string* label = &node_status_;
    switch (activity_.status()) {
      case vela::TrayActivity::Status::kIncoming:
        icon = "vela-incoming";
        label = &incoming_label_;
        break;
      case vela::TrayActivity::Status::kTransferring:
        icon = "vela-transferring";
        label = &transferring_label_;
        break;
      case vela::TrayActivity::Status::kCompleted:
        icon = "vela-completed";
        label = &completed_label_;
        break;
      case vela::TrayActivity::Status::kNode:
        break;
    }
    const auto title = "Vela · " + *label;
    app_indicator_set_icon_full(indicator_, icon, title.c_str());
    app_indicator_set_title(indicator_, title.c_str());
  }

  bool TrayAvailable() const {
    gboolean connected = FALSE;
    g_object_get(indicator_, "connected", &connected, nullptr);
    return connected;
  }

  void Event(const char* name) {
    fl_method_channel_invoke_method(background_, name, nullptr, nullptr, nullptr,
                                    nullptr);
  }

  static void Show(DesktopIntegration* self) {
    if (self->window_ == nullptr) return;
    gtk_widget_show(GTK_WIDGET(self->window_));
    gtk_window_present(self->window_);
    self->Event("visible");
  }

  static void Quit(DesktopIntegration* self) { self->RequestQuit(false); }

  void RequestQuit(bool system) {
    const auto begin = shutdown_.Start(system);
    if (begin == vela::ShutdownRequest::Begin::kIgnore) return;
    if (shutdown_timeout_ != 0) g_source_remove(shutdown_timeout_);
    shutdown_timeout_ = g_timeout_add(
        shutdown_.deadline_ms(),
        [](gpointer data) -> gboolean {
          auto* self = static_cast<DesktopIntegration*>(data);
          self->shutdown_timeout_ = 0;
          g_warning("Vela shutdown deadline expired");
          self->FinishQuit(self->shutdown_.Timeout());
          return G_SOURCE_REMOVE;
        },
        this);
    if (begin == vela::ShutdownRequest::Begin::kEscalate) return;
    fl_method_channel_invoke_method(
        background_, "shutdown", nullptr, nullptr,
        [](GObject* object, GAsyncResult* result, gpointer data) {
          std::unique_ptr<ShutdownReply> reply(static_cast<ShutdownReply*>(data));
          g_autoptr(GError) error = nullptr;
          g_autoptr(FlMethodResponse) response =
              fl_method_channel_invoke_method_finish(FL_METHOD_CHANNEL(object),
                                                     result, &error);
          g_autoptr(GObject) app = static_cast<GObject*>(g_weak_ref_get(&reply->application));
          if (app == nullptr) return;
          auto* self = static_cast<DesktopIntegration*>(g_object_get_data(app, kDesktopIntegrationKey));
          if (self == nullptr) return;
          self->FinishQuit(self->shutdown_.Reply(
              reply->generation, response != nullptr && FL_IS_METHOD_SUCCESS_RESPONSE(response)));
        },
        new ShutdownReply(application_, shutdown_.generation()));
  }

  void FinishQuit(vela::ShutdownRequest::Resolution resolution) {
    if (resolution == vela::ShutdownRequest::Resolution::kIgnore) return;
    if (shutdown_timeout_ != 0) {
      g_source_remove(shutdown_timeout_);
      shutdown_timeout_ = 0;
    }
    if (resolution == vela::ShutdownRequest::Resolution::kQuit) {
      g_application_quit(G_APPLICATION(application_));
    } else {
      g_warning("Vela could not finish shutdown");
      Show(this);
    }
  }

  static gboolean DeleteWindow(GtkWidget*, GdkEvent*, gpointer data) {
    auto* self = static_cast<DesktopIntegration*>(data);
    if (!self->shutdown_.pending() && self->background_enabled_ && self->TrayAvailable()) {
      gtk_widget_hide(GTK_WIDGET(self->window_));
    } else {
      Quit(self);
    }
    return TRUE;
  }

  static gboolean WindowMapped(GtkWidget*, GdkEvent*, gpointer data) {
    static_cast<DesktopIntegration*>(data)->Event("visible");
    return FALSE;
  }

  static gboolean WindowUnmapped(GtkWidget*, GdkEvent*, gpointer data) {
    static_cast<DesktopIntegration*>(data)->Event("hidden");
    return FALSE;
  }

  static gboolean WindowFocused(GtkWidget*, GdkEvent*, gpointer data) {
    auto* self = static_cast<DesktopIntegration*>(data);
    if (self->activity_.ClearCompletion()) {
      self->UpdateIndicator();
    }
    self->Event("visible");
    return FALSE;
  }

  static void IndicatorConnectionChanged(AppIndicator*, gboolean connected,
                                         gpointer data) {
    if (!connected) Show(static_cast<DesktopIntegration*>(data));
  }

  static void NetworkChanged(GNetworkMonitor*, gboolean, gpointer data) {
    static_cast<DesktopIntegration*>(data)->Event("networkChanged");
  }

  static void PrepareForSleep(GDBusConnection*, const gchar*, const gchar*,
                              const gchar*, const gchar*, GVariant* parameters,
                              gpointer data) {
    gboolean sleeping = FALSE;
    g_variant_get(parameters, "(b)", &sleeping);
    if (!sleeping) static_cast<DesktopIntegration*>(data)->Event("systemWake");
  }

  static void PrepareForShutdown(GDBusConnection*, const gchar*, const gchar*,
                                  const gchar*, const gchar*, GVariant* parameters,
                                  gpointer data) {
    gboolean shutting_down = FALSE;
    g_variant_get(parameters, "(b)", &shutting_down);
    if (shutting_down) static_cast<DesktopIntegration*>(data)->RequestQuit(true);
  }

  static void QueryEnd(GtkApplication*, gpointer data) {
    static_cast<DesktopIntegration*>(data)->RequestQuit(true);
  }

  static std::string AutostartPath() {
    return std::string(g_get_user_config_dir()) + "/autostart/" +
           APPLICATION_ID + ".desktop";
  }

  static bool LoginEnabled() {
    g_autoptr(GKeyFile) entry = g_key_file_new();
    return g_key_file_load_from_file(entry, AutostartPath().c_str(),
                                     G_KEY_FILE_NONE, nullptr) &&
           VelaDesktopLoginEnabled(entry, LoginCommand(nullptr));
  }

  static std::string LoginCommand(GError** error) {
    const gchar* appimage = g_getenv("APPIMAGE");
    g_autofree gchar* executable =
        appimage != nullptr && g_path_is_absolute(appimage)
            ? g_strdup(appimage)
            : g_file_read_link("/proc/self/exe", error);
    if (executable == nullptr) return {};
    try {
      return VelaDesktopExec(executable);
    } catch (const std::invalid_argument& exception) {
      g_set_error_literal(error, G_FILE_ERROR, G_FILE_ERROR_INVAL,
                            exception.what());
      return {};
    }
  }

  static bool SetLogin(bool enabled, GError** error) {
    const auto path = AutostartPath();
    if (!enabled) {
      if (g_remove(path.c_str()) == 0 || errno == ENOENT) return true;
      g_set_error(error, G_FILE_ERROR, g_file_error_from_errno(errno),
                   "Cannot remove login item: %s", g_strerror(errno));
      return false;
    }
    const auto command = LoginCommand(error);
    if (command.empty()) return false;
    g_autofree gchar* directory = g_path_get_dirname(path.c_str());
    if (g_mkdir_with_parents(directory, 0700) != 0) {
      g_set_error(error, G_FILE_ERROR, g_file_error_from_errno(errno),
                   "Cannot create login item directory: %s", g_strerror(errno));
      return false;
    }
    g_autoptr(GKeyFile) entry = g_key_file_new();
    g_key_file_set_string(entry, "Desktop Entry", "Type", "Application");
    g_key_file_set_string(entry, "Desktop Entry", "Name", "Vela");
    g_key_file_set_string(entry, "Desktop Entry", "Exec", command.c_str());
    g_key_file_set_string(entry, "Desktop Entry", "Icon", APPLICATION_ID);
    g_key_file_set_boolean(entry, "Desktop Entry", "Terminal", FALSE);
    return g_key_file_save_to_file(entry, path.c_str(), error);
  }

  void ClearOffer() {
    if (activity_.SetIncoming(false)) {
      UpdateIndicator();
    }
    if (offer_ == nullptr) return;
    notify_notification_clear_actions(offer_);
    notify_notification_close(offer_, nullptr);
    g_clear_object(&offer_);
  }

  bool Offer(const char* title, const char* message) {
    ClearOffer();
    activity_.SetIncoming(true);
    UpdateIndicator();
    g_autofree gchar* escaped = g_markup_escape_text(message, -1);
    offer_ = notify_notification_new(title, escaped, APPLICATION_ID);
    notify_notification_add_action(
        offer_, "default", "Open Vela",
        [](NotifyNotification*, char*, gpointer data) {
          Show(static_cast<DesktopIntegration*>(data));
        },
        this, nullptr);
    return notify_notification_show(offer_, nullptr);
  }

  static const char* StringArgument(FlValue* arguments, const char* key) {
    if (arguments == nullptr || fl_value_get_type(arguments) != FL_VALUE_TYPE_MAP) {
      return nullptr;
    }
    auto* value = fl_value_lookup_string(arguments, key);
    return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
               ? fl_value_get_string(value)
               : nullptr;
  }

  static void HandleBackground(FlMethodChannel*, FlMethodCall* call,
                                gpointer data) {
    auto* self = static_cast<DesktopIntegration*>(data);
    const auto* method = fl_method_call_get_name(call);
    auto* arguments = fl_method_call_get_args(call);
    g_autoptr(FlValue) result = nullptr;
    if (strcmp(method, "desktopStatus") == 0) {
      result = fl_value_new_map();
      fl_value_set_string_take(result, "running",
                                fl_value_new_bool(self->background_enabled_));
      fl_value_set_string_take(result, "trayAvailable",
                                fl_value_new_bool(self->TrayAvailable()));
      fl_value_set_string_take(result, "loginSupported", fl_value_new_bool(TRUE));
      fl_value_set_string_take(result, "loginStatus", fl_value_new_string(
          LoginEnabled() ? "enabled" : "notRegistered"));
    } else if (strcmp(method, "setDesktopBackground") == 0 ||
               strcmp(method, "setLaunchAtLogin") == 0) {
      if (arguments == nullptr ||
          fl_value_get_type(arguments) != FL_VALUE_TYPE_BOOL) {
        fl_method_call_respond_error(call, "arguments", "Expected a boolean",
                                     nullptr, nullptr);
        return;
      }
      const auto enabled = fl_value_get_bool(arguments);
      if (strcmp(method, "setDesktopBackground") == 0) {
        self->background_enabled_ = enabled;
        if (!enabled) Show(self);
      } else {
        g_autoptr(GError) error = nullptr;
        if (!SetLogin(enabled, &error)) {
          fl_method_call_respond_error(call, "login", error->message, nullptr,
                                       nullptr);
          return;
        }
        result = fl_value_new_string(enabled ? "enabled" : "notRegistered");
      }
    } else if (strcmp(method, "isVisible") == 0) {
      result = fl_value_new_bool(self->window_ != nullptr &&
                                 gtk_widget_get_visible(GTK_WIDGET(self->window_))
                                 && gtk_window_is_active(self->window_));
    } else if (strcmp(method, "getWindowVisible") == 0) {
      result = fl_value_new_bool(self->window_ != nullptr &&
                                 gtk_widget_get_visible(GTK_WIDGET(self->window_)));
    } else if (strcmp(method, "offer") == 0) {
      auto* title = StringArgument(arguments, "title");
      auto* message = StringArgument(arguments, "message");
      if (!self->Offer(title == nullptr ? "Vela" : title,
                       message == nullptr ? "Incoming transfer" : message)) {
        fl_method_call_respond_error(call, "notification",
                                     "Could not show the notification", nullptr, nullptr);
        return;
      }
    } else if (strcmp(method, "clearOffer") == 0) {
      self->ClearOffer();
    } else if (strcmp(method, "setTrayLabels") == 0) {
      const auto* open = StringArgument(arguments, "open");
      const auto* quit = StringArgument(arguments, "quit");
      const auto* incoming = StringArgument(arguments, "incoming");
      const auto* transferring = StringArgument(arguments, "transferring");
      const auto* completed = StringArgument(arguments, "completed");
      if (open == nullptr || *open == '\0' || quit == nullptr || *quit == '\0' ||
          incoming == nullptr || transferring == nullptr || completed == nullptr) {
        fl_method_call_respond_error(call, "arguments",
                                     "Expected tray labels", nullptr,
                                     nullptr);
        return;
      }
      gtk_menu_item_set_label(GTK_MENU_ITEM(self->show_item_), open);
      gtk_menu_item_set_label(GTK_MENU_ITEM(self->quit_item_), quit);
      self->incoming_label_ = incoming;
      self->transferring_label_ = transferring;
      self->completed_label_ = completed;
      self->UpdateIndicator();
    } else if (strcmp(method, "setNodeStatus") == 0) {
      if (arguments != nullptr &&
          fl_value_get_type(arguments) == FL_VALUE_TYPE_STRING) {
        self->node_status_ = fl_value_get_string(arguments);
        if (self->node_status_ == "ready") vela_update_startup_progress(false, true);
        self->UpdateIndicator();
      }
    } else if (strcmp(method, "setTransferring") == 0 ||
               strcmp(method, "transferCompleted") == 0) {
      if (arguments == nullptr || fl_value_get_type(arguments) != FL_VALUE_TYPE_BOOL) {
        fl_method_call_respond_error(call, "arguments", "Expected a boolean",
                                     nullptr, nullptr);
        return;
      }
      const bool value = fl_value_get_bool(arguments);
      if (strcmp(method, "setTransferring") == 0) {
        self->activity_.SetTransferring(value);
        self->UpdateIndicator();
      } else {
        const bool in_background =
            self->window_ == nullptr || !gtk_window_is_active(self->window_);
        self->activity_.FinishTransfer(in_background);
        self->UpdateIndicator();
        if (in_background && value) Show(self);
      }
    } else {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    fl_method_call_respond_success(call, result, nullptr);
  }

  static void HandleFiles(FlMethodChannel*, FlMethodCall* call, gpointer) {
    const auto* method = fl_method_call_get_name(call);
    auto* arguments = fl_method_call_get_args(call);
    g_autofree gchar* uri = nullptr;
    if (strcmp(method, "openUrl") == 0) {
      const auto* value = StringArgument(arguments, "url");
      g_autoptr(GUri) parsed = value == nullptr
                                 ? nullptr
                                 : g_uri_parse(value, G_URI_FLAGS_NONE, nullptr);
      const auto* scheme = parsed == nullptr ? nullptr : g_uri_get_scheme(parsed);
      if (scheme == nullptr || g_uri_get_host(parsed) == nullptr ||
          (g_ascii_strcasecmp(scheme, "https") != 0 &&
           g_ascii_strcasecmp(scheme, "http") != 0)) {
        fl_method_call_respond_error(call, "url", "Expected an HTTP(S) URL",
                                     nullptr, nullptr);
        return;
      }
      uri = g_strdup(value);
    } else if (strcmp(method, "reveal") == 0) {
      const auto* path = StringArgument(arguments, "path");
      if (path == nullptr || !g_path_is_absolute(path)) {
        fl_method_call_respond_error(call, "path", "Expected an absolute path",
                                     nullptr, nullptr);
        return;
      }
      g_autoptr(GFile) file = g_file_new_for_path(path);
      g_autoptr(GFile) parent = g_file_get_parent(file);
      const auto is_directory =
          g_file_query_file_type(file, G_FILE_QUERY_INFO_NONE, nullptr) ==
          G_FILE_TYPE_DIRECTORY;
      uri = g_file_get_uri(is_directory || parent == nullptr ? file : parent);
    } else {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    g_autoptr(GError) error = nullptr;
    if (g_app_info_launch_default_for_uri(uri, nullptr, &error)) {
      fl_method_call_respond_success(call, nullptr, nullptr);
    } else {
      fl_method_call_respond_error(call, "open", error->message, nullptr, nullptr);
    }
  }

  static void HandleClipboard(FlMethodChannel*, FlMethodCall* call, gpointer) {
    const auto* method = fl_method_call_get_name(call);
    auto* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
    if (strcmp(method, "files") == 0) {
      g_auto(GStrv) uris = gtk_clipboard_wait_for_uris(clipboard);
      g_autoptr(FlValue) paths = fl_value_new_list();
      for (gchar** uri = uris; uri != nullptr && *uri != nullptr; ++uri) {
        g_autofree gchar* path = VelaClipboardLocalPath(*uri);
        if (path != nullptr && g_utf8_validate(path, -1, nullptr)) {
          fl_value_append_take(paths, fl_value_new_string(path));
        }
      }
      fl_method_call_respond_success(call, paths, nullptr);
      return;
    }
    if (strcmp(method, "image") == 0) {
      GdkAtom* offered = nullptr;
      gint offered_count = 0;
      if (!gtk_clipboard_wait_for_targets(clipboard, &offered, &offered_count)) {
        fl_method_call_respond_success(call, nullptr, nullptr);
        return;
      }
      g_autofree GdkAtom* offered_storage = offered;
      auto* image_types = gtk_target_list_new(nullptr, 0);
      gtk_target_list_add_image_targets(image_types, 0, FALSE);
      gint supported_count = 0;
      auto* supported = gtk_target_table_new_from_list(image_types, &supported_count);
      gtk_target_list_unref(image_types);
      GdkAtom selected = GDK_NONE;
      for (gint i = 0; i < supported_count && selected == GDK_NONE; ++i) {
        auto target = gdk_atom_intern(supported[i].target, FALSE);
        for (gint j = 0; j < offered_count; ++j) {
          if (offered_storage[j] == target) {
            selected = target;
            break;
          }
        }
      }
      gtk_target_table_free(supported, supported_count);
      if (selected == GDK_NONE) {
        fl_method_call_respond_success(call, nullptr, nullptr);
        return;
      }
      g_autoptr(GtkSelectionData) selection =
          gtk_clipboard_wait_for_contents(clipboard, selected);
      const gint length = selection != nullptr ? gtk_selection_data_get_length(selection) : -1;
      if (length <= 0 || gtk_selection_data_get_format(selection) != 8) {
        fl_method_call_respond_error(call, "clipboard", "Cannot read clipboard image", nullptr, nullptr);
        return;
      }
      g_autoptr(GError) error = nullptr;
      g_autoptr(GdkPixbuf) image = VelaDecodeClipboardImage(
          gtk_selection_data_get_data(selection), static_cast<gsize>(length), &error);
      if (image == nullptr) {
        fl_method_call_respond_error(call, "clipboard", error->message, nullptr, nullptr);
        return;
      }
      g_clear_pointer(&selection, gtk_selection_data_free);
      g_autoptr(GBytes) png = VelaEncodeClipboardImage(image, &error);
      if (png == nullptr) {
        fl_method_call_respond_error(call, "clipboard", error->message, nullptr, nullptr);
        return;
      }
      gsize png_length = 0;
      const auto* data = static_cast<const uint8_t*>(g_bytes_get_data(png, &png_length));
      g_autoptr(FlValue) value = fl_value_new_uint8_list(data, png_length);
      fl_method_call_respond_success(call, value, nullptr);
      return;
    }
    if (strcmp(method, "writeFiles") == 0) {
      auto* arguments = fl_method_call_get_args(call);
      auto* paths = arguments != nullptr &&
                            fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP
                        ? fl_value_lookup_string(arguments, "paths")
                        : nullptr;
      if (paths == nullptr || fl_value_get_type(paths) != FL_VALUE_TYPE_LIST ||
          fl_value_get_length(paths) == 0) {
        fl_method_call_respond_error(call, "clipboard", "Expected file paths",
                                     nullptr, nullptr);
        return;
      }
      g_auto(GStrv) uris = g_new0(gchar*, fl_value_get_length(paths) + 1);
      for (size_t i = 0; i < fl_value_get_length(paths); ++i) {
        auto* path = fl_value_get_list_value(paths, i);
        if (fl_value_get_type(path) == FL_VALUE_TYPE_STRING) {
          uris[i] = VelaClipboardFileUri(fl_value_get_string(path));
        }
        if (uris[i] == nullptr) {
          fl_method_call_respond_error(call, "clipboard", "Invalid file path",
                                       nullptr, nullptr);
          return;
        }
      }
      GtkTargetEntry targets[] = {{const_cast<gchar*>("text/uri-list"), 0, 0}};
      auto* owned = g_steal_pointer(&uris);
      if (!gtk_clipboard_set_with_data(
              clipboard, targets, G_N_ELEMENTS(targets),
              [](GtkClipboard*, GtkSelectionData* selection, guint, gpointer data) {
                gtk_selection_data_set_uris(selection, static_cast<gchar**>(data));
              },
              [](GtkClipboard*, gpointer data) {
                g_strfreev(static_cast<gchar**>(data));
              }, owned)) {
        g_strfreev(owned);
        fl_method_call_respond_error(call, "clipboard", "Could not own clipboard",
                                     nullptr, nullptr);
        return;
      }
      gtk_clipboard_set_can_store(clipboard, nullptr, 0);
      gtk_clipboard_store(clipboard);
      fl_method_call_respond_success(call, nullptr, nullptr);
      return;
    }
    if (strcmp(method, "writeImage") != 0) {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    auto* arguments = fl_method_call_get_args(call);
    auto* bytes = arguments != nullptr &&
                          fl_value_get_type(arguments) == FL_VALUE_TYPE_MAP
                      ? fl_value_lookup_string(arguments, "bytes")
                      : nullptr;
    if (bytes == nullptr || fl_value_get_type(bytes) != FL_VALUE_TYPE_UINT8_LIST ||
        fl_value_get_length(bytes) == 0) {
      fl_method_call_respond_error(call, "clipboard", "Expected image bytes",
                                   nullptr, nullptr);
      return;
    }
    g_autoptr(GError) error = nullptr;
    g_autoptr(GdkPixbuf) image = VelaDecodeClipboardImage(
        fl_value_get_uint8_list(bytes), fl_value_get_length(bytes), &error);
    if (image == nullptr) {
      fl_method_call_respond_error(
          call, "clipboard", error == nullptr ? "Cannot decode image" : error->message,
          nullptr, nullptr);
      return;
    }
    gtk_clipboard_set_image(clipboard, image);
    gtk_clipboard_set_can_store(clipboard, nullptr, 0);
    gtk_clipboard_store(clipboard);
    fl_method_call_respond_success(call, nullptr, nullptr);
  }
};

}  // namespace

void vela_desktop_register(FlBinaryMessenger* messenger,
                           GtkApplication* application, GtkWindow* window) {
  auto* integration = new DesktopIntegration(messenger, application, window);
  g_object_set_data_full(G_OBJECT(application), kDesktopIntegrationKey, integration,
                        [](gpointer data) {
                          delete static_cast<DesktopIntegration*>(data);
                        });
}
