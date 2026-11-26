import CGtk

/// Fork: observes a scrolled window's vertical adjustment (for lazy stacks).
/// Keep the returned object alive for as long as the observation is needed.
public final class AdjustmentObserver {
    private let adjustment: GObject

    public init(scrolledWindow: OpaquePointer, _ action: @escaping () -> Void) {
        adjustment = GObject(OpaquePointer(gtk_scrolled_window_get_vadjustment(scrolledWindow)))
        adjustment.addSignal(name: "value-changed", callback: action)
    }
}
