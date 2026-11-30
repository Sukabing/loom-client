#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <libayatana-appindicator/app-indicator.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  AppIndicator* tray;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static void restore_window(MyApplication* self) {
  GtkWindow* window = gtk_application_get_active_window(GTK_APPLICATION(self));
  if (window) gtk_window_present(window);
}

static void tray_connection_changed(AppIndicator*, gboolean connected,
                                    MyApplication* self) {
  if (connected) return;
  GtkWindow* window = gtk_application_get_active_window(GTK_APPLICATION(self));
  if (window && !gtk_widget_get_visible(GTK_WIDGET(window))) {
    gtk_window_present(window);
  }
}

static gboolean close_window(GtkWidget* window, GdkEvent*, MyApplication* self) {
  if (!self->tray) return FALSE;
  gboolean connected = FALSE;
  g_object_get(self->tray, "connected", &connected, nullptr);
  if (!connected) return FALSE;
  gtk_widget_hide(window);
  return TRUE;
}

static void clear_tray(MyApplication* self) {
  if (!self->tray) return;
  g_signal_handlers_disconnect_by_data(self->tray, self);
  app_indicator_set_status(self->tray, APP_INDICATOR_STATUS_PASSIVE);
  g_clear_object(&self->tray);
}

static void handle_desktop_call(FlMethodChannel*, FlMethodCall* call,
                                gpointer data) {
  if (g_strcmp0(fl_method_call_get_name(call), "setCloseToTray") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  auto* self = MY_APPLICATION(data);
  FlValue* args = fl_method_call_get_args(call);
  if (fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
    fl_method_call_respond_error(call, "invalid_argument", "Expected a boolean",
                                 nullptr, nullptr);
    return;
  }
  if (!fl_value_get_bool(args)) {
    clear_tray(self);
  } else if (!self->tray) {
    // Ayatana marks this GTK-based constructor deprecated, but it remains the
    // constructor exposed by the package used by this runner. Keep the
    // deprecation local so -Werror still catches unrelated warnings.
    G_GNUC_BEGIN_IGNORE_DEPRECATIONS
    self->tray = app_indicator_new("loom", "mail-unread",
                                   APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
    G_GNUC_END_IGNORE_DEPRECATIONS
    app_indicator_set_title(self->tray, "Loom");
    GtkWidget* menu = gtk_menu_new();
    GtkWidget* open = gtk_menu_item_new_with_label("打开 Loom");
    GtkWidget* quit = gtk_menu_item_new_with_label("退出 Loom");
    gtk_menu_shell_append(GTK_MENU_SHELL(menu), open);
    gtk_menu_shell_append(GTK_MENU_SHELL(menu), quit);
    g_signal_connect_swapped(open, "activate", G_CALLBACK(restore_window), self);
    g_signal_connect_swapped(quit, "activate", G_CALLBACK(g_application_quit), self);
    gtk_widget_show_all(menu);
    app_indicator_set_menu(self->tray, GTK_MENU(menu));
    app_indicator_set_secondary_activate_target(self->tray, open);
    g_signal_connect(self->tray, "connection-changed",
                     G_CALLBACK(tray_connection_changed), self);
    app_indicator_set_status(self->tray, APP_INDICATOR_STATUS_ACTIVE);
  }
  fl_method_call_respond_success(call, nullptr, nullptr);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "Loom");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "Loom");
  }

  gtk_window_set_default_size(window, 1280, 720);
  gtk_widget_show(GTK_WIDGET(window));

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "loom/desktop",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, handle_desktop_call, self,
                                            nullptr);
  g_object_set_data_full(G_OBJECT(window), "loom-desktop-channel", channel,
                         g_object_unref);
  g_signal_connect(window, "delete-event", G_CALLBACK(close_window), self);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application, gchar*** arguments, int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
     g_warning("Failed to register: %s", error->message);
     *exit_status = 1;
     return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  //MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  clear_tray(MY_APPLICATION(application));
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line = my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID,
                                     "flags", G_APPLICATION_NON_UNIQUE,
                                     nullptr));
}
