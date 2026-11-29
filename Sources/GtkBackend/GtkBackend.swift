import CGtk
import Foundation
import Gtk
@_spi(Backends) import SwiftCrossUI
import GtkCHelpers

extension App {
    public typealias Backend = GtkBackend

    public var backend: GtkBackend {
        GtkBackend(appIdentifier: Self.metadata?.identifier)
    }
}

@MainActor
public final class GtkBackend {
    var gtkApp: Application

    /// A window to be returned on the next call to ``GtkBackend/createWindow``.
    /// This is necessary because Gtk creates a root window no matter what, and
    /// this needs to be returned on the first call to `createWindow`.
    var precreatedWindow: Window?

    /// All current windows associated with the application. Doesn't include the
    /// precreated window until it gets 'created' via `createWindow`.
    var windows: [Window] = []

    var rootEnvironmentChangeHandler: (() -> Void)?

    var measurementCustomLabel: CustomLabel!
    /// Scroll observers of lazy stacks, by stack widget (fork).
    var lazyStackObservers: [ObjectIdentifier: AdjustmentObserver] = [:]
    /// Widgets inserted but not yet positioned (fork: not animated).
    var freshWidgets: Set<ObjectIdentifier> = []
    /// Line-limit heights by limit + text style (fork change).
    var lineLimitHeightCache: [String: Int] = [:]

    var borderedButtonPadding: SIMD2<Int>?

    /// A protection against focusing an already focused widget again, used by FocusHandling.
    var lastFocusedWidget: ObjectIdentifier?

    // A separate initializer to satisfy `BackendFeatures.Core`'s requirements.
    public convenience init() {
        self.init(appIdentifier: nil)
    }

    /// Creates a backend instance. If `appIdentifier` is `nil`, the default
    /// identifier `com.example.SwiftCrossUIApp` is used.
    public init(appIdentifier: String?) {
        gtkApp = Application(
            applicationId: appIdentifier ?? "com.example.SwiftCrossUIApp",
            flags: SHIM_G_APPLICATION_HANDLES_OPEN
        )
        gtkApp.registerSession = true
        MainActor.assumeIsolated { installAnimationDriver() }
    }

    /// Fork: drives SwiftCrossUI's Animator with GLib timeouts (~60 Hz) and
    /// orders `withAnimation`'s cleanup after the updates it queued.
    @MainActor
    private func installAnimationDriver() {
        Animator.afterQueuedUpdates = { [weak self] action in
            self?.runInMainThread(action: action)
        }
        Animator.scheduleFrames = { step in
            let context = FrameStepContext(step: step)
            g_timeout_add_full(
                Int32(G_PRIORITY_DEFAULT),
                16,
                { context in
                    let box = Unmanaged<FrameStepContext>.fromOpaque(context!).takeUnretainedValue()
                    return MainActor.assumeIsolated { box.step() } ? 1 : 0
                },
                Unmanaged.passRetained(context).toOpaque(),
                { context in
                    guard let context else { return }
                    Unmanaged<FrameStepContext>.fromOpaque(context).release()
                }
            )
        }
    }

    var globalCSSProvider: CSSProvider?

    private struct LogLocation: Hashable, Equatable {
        let file: String
        let line: Int
        let column: Int
    }

    private var logsPerformed: Set<LogLocation> = []

    func debugLogOnce(
        _ message: String,
        file: String = #file,
        line: Int = #line,
        column: Int = #column
    ) {
        #if DEBUG
            let location = LogLocation(file: file, line: line, column: column)
            if logsPerformed.insert(location).inserted {
                logger.notice("\(message)")
            }
        #endif
    }

    static func cssProperties(
        for environment: EnvironmentValues,
        isControl: Bool = false
    ) -> [CSSProperty] {
        var properties: [CSSProperty] = []
        properties.append(
            .foregroundColor(
                environment.suggestedForegroundColor.resolve(in: environment).gtkColor
            )
        )
        let font = environment.resolvedFont
        switch font.identifier.kind {
            case .system:
                properties.append(.fontSize(font.pointSize))
                // For some reason I had to tweak these a bit to make them match
                // up with AppKit's font weights. I didn't have to do that for
                // Gtk3Backend (which matches SwiftUI's text layout and rendering
                // remarkbly well).
                let weightNumber =
                    switch font.weight {
                        case .ultraLight:
                            200
                        case .thin:
                            300
                        case .light:
                            400
                        case .regular:
                            500
                        case .medium:
                            600
                        case .semibold:
                            700
                        case .bold:
                            700
                        case .heavy:
                            800
                        case .black:
                            900
                    }
                properties.append(.fontWeight(weightNumber))
                switch font.design {
                    case .monospaced:
                        properties.append(.fontFamily("monospace"))
                    case .default:
                        break
                }
        }

        if font.isItalic {
            properties.append(.fontStyle("italic"))
        }

        // Fork: tracking and line spacing, which GTK applies as the Pango letter-spacing and
        // absolute line-height attributes `Pango.getTextSize` measures with (`textSpacing`).
        let spacing = textSpacing(for: environment)
        if spacing.letterSpacing != 0 {
            properties.append(CSSProperty(key: "letter-spacing", value: "\(spacing.letterSpacing)px"))
        }
        if let lineHeight = spacing.lineHeight {
            properties.append(CSSProperty(key: "line-height", value: "\(lineHeight)px"))
        }

        if isControl {
            properties.append(.backgroundColor(controlBackgroundColor(for: environment)))
            properties.append(CSSProperty(key: "border", value: "none"))
            properties.append(CSSProperty(key: "box-shadow", value: "none"))
        }

        return properties
    }

    /// Fork: the letter spacing and the absolute line height (the font's line height plus the
    /// line spacing, nil without spacing) that both the label's CSS and its measurement use.
    static func textSpacing(for environment: EnvironmentValues) -> (letterSpacing: Double, lineHeight: Double?) {
        let lineSpacing = environment.textLineSpacing
        return (
            environment.textTracking,
            lineSpacing == 0 ? nil : environment.resolvedFont.lineHeight + lineSpacing
        )
    }

    static func controlBackgroundColor(for environment: borrowing EnvironmentValues) -> Gtk.Color {
        switch environment.colorScheme {
            case .light:
                Color(0.9, 0.9, 0.9, 1)
            case .dark:
                Color(1, 1, 1, 0.1)
        }
    }
}

/// Fork: context for the animation frame timeout.
final class FrameStepContext {
    let step: @MainActor () -> Bool
    init(step: @escaping @MainActor () -> Bool) { self.step = step }
}
