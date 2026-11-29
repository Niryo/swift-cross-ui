import CGtk

public class Pango {
    /// Fork change (port of upstream's Gtk3 fix #820): the widget's cached
    /// context (borrowed, not unreffed) and one reusable layout, instead of
    /// `gtk_widget_create_pango_context` + a new layout per measurement.
    private let pangoContext: OpaquePointer
    private let layout: OpaquePointer

    public init(for widget: Widget) {
        pangoContext = gtk_widget_get_pango_context(widget.widgetPointer)
        layout = pango_layout_new(pangoContext)!
        pango_layout_set_wrap(layout, PANGO_WRAP_WORD_CHAR)
    }

    deinit {
        g_object_unref(UnsafeMutableRawPointer(layout))
    }

    /// Gets the size of the given text in pixels using the default font. If supplied, `proposedWidth`
    /// acts as a suggested width. The text will attempt to take up less than or equal to the proposed
    /// width but if the text wrapping strategy doesn't allow the text to become as small as required
    /// than it may take up more the proposed width.
    ///
    /// Uses the `PANGO_WRAP_WORD_CHAR` text wrapping mode.
    public func getTextSize(
        _ text: String,
        ellipsize: EllipsizeMode,
        proposedWidth: Double? = nil,
        proposedHeight: Double? = nil,
        letterSpacing: Double = 0,
        lineHeight: Double? = nil
    ) -> (width: Int, height: Int) {
        pango_layout_set_text(layout, text, Int32(text.utf8.count))
        // Fork: the letter spacing and absolute line height a label's CSS gives its own layout.
        if letterSpacing != 0 || lineHeight != nil {
            let attributes = pango_attr_list_new()
            if letterSpacing != 0 {
                pango_attr_list_insert(attributes, pango_attr_letter_spacing_new(Int32((letterSpacing * Double(PANGO_SCALE)).rounded())))
            }
            if let lineHeight {
                pango_attr_list_insert(attributes, pango_attr_line_height_new_absolute(Int32((lineHeight * Double(PANGO_SCALE)).rounded())))
            }
            pango_layout_set_attributes(layout, attributes)
            pango_attr_list_unref(attributes)
        } else {
            pango_layout_set_attributes(layout, nil)
        }
        pango_layout_set_ellipsize(layout, ellipsize.toGtk())

        if let proposedWidth {
            pango_layout_set_width(
                layout,
                Int32((proposedWidth * Double(PANGO_SCALE)).rounded(.towardZero))
            )
        } else {
            pango_layout_set_width(layout, -1)
        }
        if let proposedHeight {
            pango_layout_set_height(
                layout,
                Int32((proposedHeight * Double(PANGO_SCALE)).rounded(.towardZero))
            )
        } else {
            pango_layout_set_height(layout, -1)
        }

        var width: Int32 = 0
        var height: Int32 = 0
        pango_layout_get_pixel_size(layout, &width, &height)

        return (
            Int(width),
            Int(height)
        )
    }
}
