#include "gtk_helpers.h"

GtkWidget *wrapped_gtk_message_dialog_new() {
    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return gtk_message_dialog_new(
        NULL,
        GTK_DIALOG_MODAL | GTK_DIALOG_DESTROY_WITH_PARENT,
        GTK_MESSAGE_INFO,
        GTK_BUTTONS_NONE,
        ""
    );
    #pragma clang diagnostic pop
}

const GConnectFlags SHIM_G_CONNECT_AFTER = G_CONNECT_AFTER;
const GConnectFlags SHIM_G_CONNECT_SWAPPED = G_CONNECT_AFTER;
const GApplicationFlags SHIM_G_APPLICATION_HANDLES_OPEN = G_APPLICATION_HANDLES_OPEN;

/* Fork: an autohide popover takes the keyboard while it is open. On X11 that is a keyboard grab,
 * which the X server reports to the popover's window as a focus loss, so GTK makes the window
 * inactive while the popover shows and active again once it closes. The backend uses these to
 * keep such a window active, as a macOS window stays while its menu or popover shows. */
static GPtrArray *gtk_open_popovers = NULL;
static void (*gtk_open_popovers_closed)(void) = NULL;

static void gtk_open_popover_gone(gpointer data, GObject *gone) {
    g_ptr_array_remove(gtk_open_popovers, gone);
}

static guint gtk_open_popovers_check = 0;

static gboolean gtk_open_popovers_run_closed(gpointer data) {
    gtk_open_popovers_check = 0;
    if (gtk_open_popovers_closed) gtk_open_popovers_closed();
    return G_SOURCE_REMOVE;
}

static gboolean gtk_open_popovers_hook(GSignalInvocationHint *hint, guint count, const GValue *values, gpointer data) {
    GObject *object = g_value_get_object(&values[0]);
    if (!GTK_IS_POPOVER(object)) return TRUE;
    if (GPOINTER_TO_INT(data)) {
        if (gtk_popover_get_autohide(GTK_POPOVER(object)) && !g_ptr_array_find(gtk_open_popovers, object, NULL)) {
            g_ptr_array_add(gtk_open_popovers, object);
            g_object_weak_ref(object, gtk_open_popover_gone, NULL);
        }
    } else if (g_ptr_array_remove(gtk_open_popovers, object)) {
        g_object_weak_unref(object, gtk_open_popover_gone, NULL);
        // The focus the grab took comes back with an X event after the popover is gone: checked
        // at once, the window would read as inactive for that moment and update twice.
        if (gtk_open_popovers_closed && !gtk_open_popovers_check)
            gtk_open_popovers_check = g_timeout_add(500, gtk_open_popovers_run_closed, NULL);
    }
    return TRUE;
}

void gtk_track_open_popovers(void (*closed)(void)) {
    gtk_open_popovers_closed = closed;
    if (gtk_open_popovers) return;
    gtk_open_popovers = g_ptr_array_new();
    g_signal_add_emission_hook(g_signal_lookup("map", GTK_TYPE_WIDGET), 0, gtk_open_popovers_hook, GINT_TO_POINTER(1), NULL);
    g_signal_add_emission_hook(g_signal_lookup("unmap", GTK_TYPE_WIDGET), 0, gtk_open_popovers_hook, GINT_TO_POINTER(0), NULL);
}

gboolean gtk_window_has_open_popover(GtkWindow *window) {
    if (!gtk_open_popovers) return FALSE;
    for (guint index = 0; index < gtk_open_popovers->len; index++) {
        GtkWidget *popover = g_ptr_array_index(gtk_open_popovers, index);
        if (gtk_widget_get_mapped(popover) && gtk_widget_get_root(popover) == GTK_ROOT(window)) return TRUE;
    }
    return FALSE;
}
