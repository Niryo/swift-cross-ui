#if os(Linux)
    import CoreFoundation
#endif
import CGtk
import Foundation
import Gtk
@_spi(Backends) import SwiftCrossUI

extension GtkBackend: BackendFeatures.Core {
    public var deviceClass: DeviceClass { .desktop }

    public func runMainLoop(_ callback: @escaping @MainActor () -> Void) {
        gtkApp.run { window in
            self.measurementCustomLabel = (self.createTextView() as! CustomLabel)
            self.precreatedWindow = window
            // Fork: the system font's family for GTK's own widgets (menus, tooltips, entries,
            // text views), which inherit it from their window or popover, set before the first
            // view is built. Text SwiftCrossUI styles names the family itself (cssProperties).
            if let family = Self.systemFontFamilyCSS {
                let fontProvider = CSSProvider()
                fontProvider.loadCss(from: "window, tooltip, popover { font-family: \(family); }")
                self.systemFontCSSProvider = fontProvider
            }
            callback()

            let provider = CSSProvider()
            provider.loadCss(
                from: """
                    list {
                        background: none;
                    }

                    list > row {
                        padding: 0;
                        min-height: 0;
                    }

                    .navigation-sidebar {
                        margin: 0;
                        padding: 0;
                    }

                    .navigation-sidebar > row { margin: 0;
                        padding: 0;
                    }
                    """
            )

            // Keep a reference around so that the provider doesn't get removed as
            // soon as we exit this scope.
            self.globalCSSProvider = provider

            #if !os(macOS)
                Self.mainRunLoopTicklingLoop()
            #endif
        }
    }

    #if os(Linux)
        private static func mainRunLoopTicklingLoop(
            nextDelayMilliseconds: Int = 5,
            activeUntil: ContinuousClock.Instant = .now + .milliseconds(250)
        ) {
            Self.runInMainThread(afterMilliseconds: nextDelayMilliseconds) {
                let mode = kCFRunLoopDefaultMode
                let servicedSource = CFRunLoopRunInMode(mode, 0, true) == .handledSource
                let now = ContinuousClock.now
                let nextActiveUntil = servicedSource ? now + .milliseconds(150) : activeUntil
                let maximumDelay = now < nextActiveUntil ? 5 : 50

                // Honor Foundation's next timer even when there is no active queue source.
                let nextFireDate = CFRunLoopGetNextTimerFireDate(CFRunLoopGetMain(), mode)
                let delay = if nextFireDate > 0 {
                    Int(max(0, min(Double(maximumDelay), (nextFireDate - CFAbsoluteTimeGetCurrent()) * 1000)))
                } else {
                    maximumDelay
                }
                Self.mainRunLoopTicklingLoop(nextDelayMilliseconds: delay, activeUntil: nextActiveUntil)
            }
        }
    #else
        private static func mainRunLoopTicklingLoop(nextDelayMilliseconds: Int? = nil) {
            Self.runInMainThread(afterMilliseconds: nextDelayMilliseconds ?? 50) {
                // This performs one pass through the run loop
                let nextDate = RunLoop.main.limitDate(forMode: .default)

                // This isn't expected to be nil, but if it is we can just loop
                // again quickly with the default delay.
                let nextDelay = nextDate.map {
                    return max(min(Int($0.timeIntervalSinceNow * 1000), 50), 0)
                }
                mainRunLoopTicklingLoop(nextDelayMilliseconds: nextDelay)
            }
        }
    #endif

    public func runInMainThread(action: @escaping @MainActor () -> Void) {
        let action = ThreadActionContext(action: action)
        // Fork: below GTK's layout and redraw (GDK_PRIORITY_REDRAW), so a steady stream of
        // updates can't starve the frame clock and leave the window showing a stale frame.
        g_idle_add_full(
            G_PRIORITY_DEFAULT_IDLE,
            { context in
                guard let context else {
                    fatalError("Gtk action callback called without context")
                }

                let action = Unmanaged<ThreadActionContext>.fromOpaque(context)
                    .takeUnretainedValue()
                let innerAction = action.action
                MainActor.assumeIsolated {
                    innerAction()
                }

                return 0
            },
            Unmanaged<ThreadActionContext>.passRetained(action).toOpaque(),
            // Fork: release the context (it leaked once per call before).
            { context in
                guard let context else { return }
                Unmanaged<ThreadActionContext>.fromOpaque(context).release()
            }
        )
    }

    private static func runInMainThread(
        afterMilliseconds delay: Int,
        action: @escaping @MainActor () -> Void
    ) {
        let action = ThreadActionContext(action: action)
        g_timeout_add_full(
            0,
            guint(max(delay, 0)),
            { context in
                guard let context else {
                    fatalError("Gtk action callback called without context")
                }

                let action = Unmanaged<ThreadActionContext>.fromOpaque(context)
                    .takeUnretainedValue()
                let innerAction = action.action
                MainActor.assumeIsolated {
                    innerAction()
                }

                // Cancel the recurring timeout after one iteration
                return 0
            },
            Unmanaged<ThreadActionContext>.passRetained(action).toOpaque(),
            // Fork: release the context (it leaked once per call before).
            { context in
                guard let context else { return }
                Unmanaged<ThreadActionContext>.fromOpaque(context).release()
            }
        )
    }

    private func getPreferredColorScheme() -> ColorScheme {
        #if os(Linux)
            let colorSchemeId: UInt32? = try? Freedesktop.Portal.Settings.Appearance.ColorScheme
                .read()

            // https://github.com/flatpak/xdg-desktop-portal/blob/fae2c09a530eeef30af8d6401870fd5bae5d3989/data/org.freedesktop.portal.Settings.xml#L38
            if colorSchemeId == 1 {
                return .dark
            } else if colorSchemeId == 2 {
                return .light
            }
        #endif

        // TODO: Implement this stuff for MacOS & Windows
        return .light
    }

    public func computeRootEnvironment(defaultEnvironment: EnvironmentValues) -> EnvironmentValues {
        defaultEnvironment
            .with(\.colorScheme, getPreferredColorScheme())
            .with(\.appPhase, windows.contains { isActive($0) } ? .active : .inactive)
    }

    public func setRootEnvironmentChangeHandler(
        to action: @escaping @Sendable @MainActor () -> Void
    ) {
        // TODO: React to theme changes
        self.rootEnvironmentChangeHandler = action
        _ = Freedesktop.Portal.Settings.Appearance.ColorScheme.subscribe { _ in
            action()
        }
    }
}
