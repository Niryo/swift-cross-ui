import CGtk
import Gtk
import GtkCHelpers
@_spi(Backends) import SwiftCrossUI

extension GtkBackend: BackendFeatures.CoreWindowing {
    public typealias Window = Gtk.ApplicationWindow

    public var supportsMultipleWindows: Bool { true }
    public var canOverrideWindowColorScheme: Bool { false }
    public var restoresWindowFrames: Bool { false }

    public func createWindow(withDefaultSize defaultSize: SIMD2<Int>?, id: String) -> Window {
        let window: Gtk.ApplicationWindow
        if let precreatedWindow {
            self.precreatedWindow = nil
            window = precreatedWindow
        } else {
            window = Gtk.ApplicationWindow(application: gtkApp)
        }

        windows.append(window)

        if let defaultSize {
            window.defaultSize = Size(
                width: defaultSize.x,
                height: defaultSize.y
            )
        }

        window.setChild(Gtk.Box())

        // Fork: only a change of the activity the environment reports updates the views: each
        // update recomputes the environment from the root, and a changed scene phase keeps every
        // view below from reusing its layout, so the whole window was laid out again whenever a
        // menu or popover opened or closed (see `isActive(_:)`).
        reportedActivity[ObjectIdentifier(window)] = isActive(window)
        Self.trackOpenPopovers(self)
        window.notifyIsActive = { [weak self, weak window] _ in
            guard let self, let window else { return }
            self.reportActivityChange(of: window)
        }

        return window
    }

    public func updateWindow(_ window: Window, environment: EnvironmentValues) {
        // TODO(stackotter): Support preferredColorScheme
    }

    public func setTitle(ofWindow window: Window, to title: String) {
        window.title = title
    }

    public func setChild(ofWindow window: Window, to child: Widget) {
        let container = wrapInCustomRootContainer(child)
        window.setChild(container)
    }

    public func size(ofWindow window: Window) -> SIMD2<Int> {
        let child = window.getChild() as! CustomRootWidget
        let size = child.getSize()
        return SIMD2(size.width, size.height)
    }

    public func isWindowProgrammaticallyResizable(_ window: Window) -> Bool {
        // TODO: Detect whether window is fullscreen
        return true
    }

    public func setSize(ofWindow window: Window, to newSize: SIMD2<Int>) {
        let child = window.getChild() as! CustomRootWidget
        window.size = Size(
            width: newSize.x,
            height: newSize.y + menubarHeight(ofWindow: window)
        )
        child.preemptAllocatedSize(allocatedWidth: newSize.x, allocatedHeight: newSize.y)
    }

    public func setSizeLimits(
        ofWindow window: Window,
        minimum minimumSize: SIMD2<Int>,
        maximum maximumSize: SIMD2<Int>?
    ) {
        window.setMinimumSize(to: Size(width: minimumSize.x, height: minimumSize.y))

        // NB: GTK does not support setting maximum sizes for widgets. It just doesn't.
        // https://discourse.gnome.org/t/how-to-build-fixed-size-windows-in-gtk-4/22807/10
        if maximumSize != nil {
            debugLogOnce("GTK does not support setting maximum window sizes")
        }
    }

    public func setResizeHandler(
        ofWindow window: Window,
        to action: @escaping (_ newSize: SIMD2<Int>) -> Void
    ) {
        let child = window.getChild() as! CustomRootWidget
        child.setResizeHandler { size in
            self.runInMainThread {
                action(SIMD2(size.width, size.height))
            }
        }
    }

    public func show(window: Window) {
        window.show()
    }

    public func activate(window: Window) {
        window.present()
    }

    public func computeWindowEnvironment(
        window: Window,
        rootEnvironment: EnvironmentValues
    ) -> EnvironmentValues {
        // TODO: Record window scale factor in here
        rootEnvironment
            .with(\.scenePhase, isActive(window) ? .active : .inactive)
    }

    public func setWindowEnvironmentChangeHandler(
        of window: Window,
        to action: @escaping @Sendable @MainActor () -> Void
    ) {
        // TODO: Notify when window scale factor changes
    }

    /// Fork: whether `window` is active for the views, as on macOS: a window whose own menu or
    /// popover is open stays active. An autohide popover takes the keyboard, which X11 reports to
    /// its window as a focus loss (a keyboard grab), so GTK made the window inactive while it
    /// showed, and active again once it closed.
    func isActive(_ window: Gtk.Window) -> Bool {
        window.isActive
            || gtk_window_has_open_popover(UnsafeMutableRawPointer(window.widgetPointer).assumingMemoryBound(to: GtkWindow.self)) != 0
    }

    func reportActivityChange(of window: Gtk.Window) {
        let active = isActive(window)
        let key = ObjectIdentifier(window)
        guard reportedActivity[key] != active else { return }
        reportedActivity[key] = active
        rootEnvironmentChangeHandler?()
    }

    /// The backend whose windows a closed popover may leave inactive: a window that lost the
    /// focus while its popover showed (another application was chosen) learns it once it closes.
    nonisolated(unsafe) private static weak var popoverTracker: GtkBackend?

    private static func trackOpenPopovers(_ backend: GtkBackend) {
        popoverTracker = backend
        gtk_track_open_popovers {
            MainActor.assumeIsolated {
                guard let backend = GtkBackend.popoverTracker else { return }
                for window in backend.windows { backend.reportActivityChange(of: window) }
            }
        }
    }

    func wrapInCustomRootContainer(_ widget: Widget) -> Widget {
        let container = CustomRootWidget()
        container.setChild(to: widget)
        return container
    }

    func menubarHeight(ofWindow window: Window) -> Int {
        #if os(macOS)
            return 0
        #else
            if window.showMenuBar {
                // TODO: Don't hardcode this (if possible), because some Gtk
                //   themes may affect the height of the menu bar.
                25
            } else {
                0
            }
        #endif
    }
}
