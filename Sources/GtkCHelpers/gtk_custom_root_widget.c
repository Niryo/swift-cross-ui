#include "gtk_custom_root_widget.h"

G_DEFINE_FINAL_TYPE(GtkCustomRootWidget, gtk_custom_root_widget, GTK_TYPE_WIDGET)

static void gtk_custom_root_widget_init(GtkCustomRootWidget *self) {}

static void gtk_custom_root_widget_class_init(GtkCustomRootWidgetClass *klass) {
    GtkWidgetClass *widget_class = GTK_WIDGET_CLASS (klass);
    widget_class->measure = gtk_custom_root_widget_measure;
    widget_class->size_allocate = gtk_custom_root_widget_allocate;
    widget_class->get_request_mode = gtk_custom_root_widget_size_request_mode;
}

GtkSizeRequestMode gtk_custom_root_widget_size_request_mode(GtkWidget *widget) {
    return GTK_SIZE_REQUEST_HEIGHT_FOR_WIDTH;
}

void gtk_custom_root_widget_measure(
    GtkWidget *widget,
    GtkOrientation orientation,
    int for_size,
    int *minimum,
    int *natural,
    int *minimum_baseline,
    int *natural_baseline
) {
    GtkCustomRootWidget *root_widget = GTK_CUSTOM_ROOT_WIDGET(widget);
    // Fork: measure the child too, though its size doesn't decide the root's. GTK expects every
    // widget it allocates to have been measured since its last resize; an unmeasured child stays
    // marked as needing a resize, which stops later resizes from below reaching the window, and
    // views inserted by an update are then never allocated.
    if (root_widget->child) {
        int child_minimum = 0, child_natural = 0;
        gtk_widget_measure(root_widget->child, orientation, -1, &child_minimum, &child_natural, NULL, NULL);
    }
    switch (orientation) {
        case GTK_ORIENTATION_HORIZONTAL:
            *minimum = root_widget->minimum_width;
            *natural = 0;
            break;
        case GTK_ORIENTATION_VERTICAL:
            *minimum = root_widget->minimum_height;
            *natural = 0;
            break;
    }
}

static gboolean gtk_custom_root_widget_dispatch_resize(gpointer data) {
    GtkCustomRootWidget *root_widget = GTK_CUSTOM_ROOT_WIDGET(data);
    root_widget->resize_source = 0;
    if (root_widget->resize_callback != NULL) {
        CustomWidgetSize size = { .width = root_widget->pending_width, .height = root_widget->pending_height };
        root_widget->resize_callback(root_widget->resize_callback_data, size);
    }
    return G_SOURCE_REMOVE;
}

void gtk_custom_root_widget_allocate(
    GtkWidget *widget,
    int width,
    int height,
    int baseline
) {
    GtkCustomRootWidget *root_widget = GTK_CUSTOM_ROOT_WIDGET(widget);
    int child_minimum = 0, child_natural = 0;
    gtk_widget_measure(root_widget->child, GTK_ORIENTATION_HORIZONTAL, -1, &child_minimum, &child_natural, NULL, NULL);
    // Fork: GTK only needs the child measured before it is allocated; SwiftCrossUI has laid it
    // out already. During a transition a child can reach past the window for a few frames (a
    // page sliding in), and a height asked for at the window's narrower width warned each frame.
    int for_width = width > child_minimum ? width : child_minimum;
    gtk_widget_measure(root_widget->child, GTK_ORIENTATION_VERTICAL, for_width, &child_minimum, &child_natural, NULL, NULL);
    gtk_widget_allocate(root_widget->child, width, height, 0, NULL);

    root_widget->has_been_allocated = true;

    if (width == root_widget->allocated_width && height == root_widget->allocated_height) {
        return;
    }

    root_widget->allocated_width = width;
    root_widget->allocated_height = height;

    // Fork: the callback updates the widget tree, which must not change during size allocation
    // (GTK never allocates a child inserted part way through it), so it runs once allocation ends.
    root_widget->pending_width = width;
    root_widget->pending_height = height;
    if (root_widget->resize_callback != NULL && root_widget->resize_source == 0) {
        root_widget->resize_source = g_idle_add_full(G_PRIORITY_HIGH_IDLE, gtk_custom_root_widget_dispatch_resize,
                                                     g_object_ref(root_widget), g_object_unref);
    }
}

GtkWidget *gtk_custom_root_widget_new(void) {
    GtkCustomRootWidget *widget = g_object_new(GTK_CUSTOM_ROOT_WIDGET_TYPE, NULL);
    widget->child = NULL;
    widget->resize_callback = NULL;
    widget->resize_callback_data = NULL;
    widget->minimum_width = 0;
    widget->minimum_height = 0;
    widget->allocated_width = 0;
    widget->allocated_height = 0;
    widget->has_been_allocated = false;
    widget->pending_width = 0;
    widget->pending_height = 0;
    widget->resize_source = 0;

    return GTK_WIDGET(widget);
}

void gtk_custom_root_widget_set_child(GtkCustomRootWidget *self, GtkWidget *child) {
    self->child = child;
    gtk_widget_set_parent(child, GTK_WIDGET(self));
}

void gtk_custom_root_widget_get_size(GtkCustomRootWidget *widget, gint *width, gint *height) {
    if (widget->has_been_allocated) {
        *width = widget->allocated_width;
        *height = widget->allocated_height;
    } else {
        *width = 0;
        *height = 0;
    }
}

void gtk_custom_root_widget_set_minimum_size(
    GtkCustomRootWidget *self,
    gint minimum_width,
    gint minimum_height
) {
    self->minimum_width = minimum_width;
    self->minimum_height = minimum_height;
    gtk_widget_queue_resize(GTK_WIDGET(self));
}

void gtk_custom_root_widget_preempt_allocated_size(
    GtkCustomRootWidget *self,
    gint allocated_width,
    gint allocated_height
) {
    self->allocated_width = allocated_width;
    self->allocated_height = allocated_height;
}

void gtk_custom_root_widget_set_resize_callback(
    GtkCustomRootWidget *self,
    void (*callback)(void*, CustomWidgetSize),
    void *data
) {
    self->resize_callback = callback;
    self->resize_callback_data = data;
}

typedef struct { GtkFixed parent_instance; } GtkPassthroughFixed;
typedef struct { GtkFixedClass parent_class; } GtkPassthroughFixedClass;

G_DEFINE_TYPE(GtkPassthroughFixed, gtk_passthrough_fixed, GTK_TYPE_FIXED)

static gboolean gtk_passthrough_fixed_contains(GtkWidget *widget, double x, double y) {
    return FALSE;
}

static void gtk_passthrough_fixed_init(GtkPassthroughFixed *self) {}

/// Fork: a container SwiftCrossUI has sized measures as that size. GtkFixed's own measure
/// covers every child's extent, so a child animating its size or position past its parent
/// (a sidebar sliding out) made the parent's minimum, and the window's, larger than its size
/// for each frame, and GTK warned on every measure. SwiftCrossUI places and sizes every child
/// itself, so the children never need to grow the container.
static void gtk_passthrough_fixed_measure(GtkWidget *widget, GtkOrientation orientation, int for_size,
                                          int *minimum, int *natural, int *minimum_baseline, int *natural_baseline) {
    int width = -1, height = -1;
    gtk_widget_get_size_request(widget, &width, &height);
    int request = orientation == GTK_ORIENTATION_HORIZONTAL ? width : height;
    if (request >= 0) {
        // GTK raises the result to the size request itself.
        *minimum = 0;
        *natural = 0;
        return;
    }
    GTK_WIDGET_CLASS(gtk_passthrough_fixed_parent_class)->measure(widget, orientation, for_size, minimum, natural,
                                                                   minimum_baseline, natural_baseline);
}

static void gtk_passthrough_fixed_class_init(GtkPassthroughFixedClass *klass) {
    GTK_WIDGET_CLASS(klass)->contains = gtk_passthrough_fixed_contains;
    GTK_WIDGET_CLASS(klass)->measure = gtk_passthrough_fixed_measure;
    // A group, as macOS reports a container view: GTK names no element with the generic role,
    // so an accessible label set on a container would otherwise never reach assistive tools.
    gtk_widget_class_set_accessible_role(GTK_WIDGET_CLASS(klass), GTK_ACCESSIBLE_ROLE_GROUP);
}

GtkWidget *gtk_passthrough_fixed_new(void) {
    return g_object_new(gtk_passthrough_fixed_get_type(), NULL);
}
