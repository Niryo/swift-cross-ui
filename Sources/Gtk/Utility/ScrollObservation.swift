import CGtk

/// Fork: observes a scrolled window's vertical adjustment (for lazy stacks).
/// Keep the returned object alive for as long as the observation is needed.
public final class AdjustmentObserver {
    private let adjustment: GObject

    public init?(scrolledWindow: OpaquePointer, _ action: @escaping () -> Void) {
        guard let pointer = gtk_scrolled_window_get_vadjustment(scrolledWindow) else { return nil }
        adjustment = GObject(pointer)
        var lastOffset = gtk_adjustment_get_value(pointer)
        var lastHeight = gtk_adjustment_get_page_size(pointer)
        func viewportChanged() {
            let offset = gtk_adjustment_get_value(pointer)
            let height = gtk_adjustment_get_page_size(pointer)
            guard offset != lastOffset || height != lastHeight else { return }
            lastOffset = offset
            lastHeight = height
            action()
        }
        adjustment.addSignal(name: "value-changed", callback: viewportChanged)
        adjustment.addSignal(name: "changed", callback: viewportChanged)
    }
}
