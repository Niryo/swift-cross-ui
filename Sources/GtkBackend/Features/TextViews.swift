import CGtk
import Gtk
@_spi(Backends) import SwiftCrossUI

extension GtkBackend: BackendFeatures.TextViews {
    public func size(
        of text: String,
        whenDisplayedIn widget: Widget,
        proposedWidth: Int?,
        proposedHeight: Int?,
        environment: EnvironmentValues
    ) -> SIMD2<Int> {
        // Fork change: text measurement is pure given the text, the widget's
        // style (font etc., which `updateTextView` has already applied as
        // CSS), the line limit and the proposal, so each widget remembers its
        // recent measurements. Unchanged labels in a re-laid-out card no
        // longer reshape their text with Pango/HarfBuzz.
        let key = TextMeasurementKey(
            text: text,
            style: widget.css.bodyRepresentation,
            lineLimit: environment.lineLimitSettings.map { "\($0.limit)/\($0.reservesSpace)" },
            truncationMode: environment.truncationMode,
            proposedWidth: proposedWidth,
            proposedHeight: proposedHeight
        )
        let cache = widget.textMeasurements as? TextMeasurementCache ?? {
            let cache = TextMeasurementCache()
            widget.textMeasurements = cache
            return cache
        }()
        if let size = cache.entries[key] {
            return size
        }
        let size = uncachedSize(
            of: text,
            whenDisplayedIn: widget,
            proposedWidth: proposedWidth,
            proposedHeight: proposedHeight,
            environment: environment
        )
        if cache.entries.count >= 16 {
            cache.entries.removeAll(keepingCapacity: true)
        }
        cache.entries[key] = size
        return size
    }

    func uncachedSize(
        of text: String,
        whenDisplayedIn widget: Widget,
        proposedWidth: Int?,
        proposedHeight: Int?,
        environment: EnvironmentValues
    ) -> SIMD2<Int> {
        let ellipsize: EllipsizeMode
        if let widget = widget as? CustomLabel {
            ellipsize = widget.ellipsize
        } else if widget as? TextView != nil {
            // We don't ellipsize multi-line text editors
            ellipsize = .none
        } else {
            logger.warning(
                "\(#function) called with unexpected widget type \(type(of: widget))"
            )
            ellipsize = .none
        }

        LayoutStats.textMeasurements += 1
        let pango = measurementPango(for: widget)
        let spacing = Self.textSpacing(for: environment)
        let (measuredWidth, height) = pango.getTextSize(
            text,
            ellipsize: proposedHeight == nil ? .none : ellipsize,
            proposedWidth: proposedWidth.map(Double.init),
            proposedHeight: proposedHeight.map(Double.init),
            letterSpacing: spacing.letterSpacing,
            lineHeight: spacing.lineHeight
        )

        var imposedHeight = height
        // Fork: Pango rounds tracked glyph advances when it measures, and a label allocated that
        // rounded width can still ellipsize its last character, so tracked text takes the
        // rounding pixel when the proposal has room for it.
        var width = measuredWidth
        if spacing.letterSpacing != 0, width > 0, width + 1 <= proposedWidth ?? .max {
            width += 1
        }

        if let lineLimitSettings = environment.lineLimitSettings {
            // Fork change: the height of `limit` lines only depends on the
            // text style, so it's cached instead of restyling the measurement
            // label (a CSS reload) on every measurement.
            let cacheKey =
                "\(lineLimitSettings.limit)|" + Self.cssProperties(for: environment)
                .map(\.stringRepresentation).joined()
            let heightLimit: Int
            if let cached = lineLimitHeightCache[cacheKey] {
                heightLimit = cached
            } else {
                let multilineString = [String](repeating: "a", count: lineLimitSettings.limit)
                    .joined(separator: "\n")
                // Fork change: measured with the text widget's own Pango, whose font is the
                // widget's CSS. The shared measurement label didn't take its new CSS before
                // measuring, so the cached limit could come from another style's font (a
                // 13 pt semibold line limited to an 11 pt line's height).
                heightLimit = pango.getTextSize(
                    multilineString,
                    ellipsize: .none,
                    proposedWidth: nil,
                    proposedHeight: nil,
                    letterSpacing: spacing.letterSpacing,
                    lineHeight: spacing.lineHeight
                ).height
                lineLimitHeightCache[cacheKey] = heightLimit
            }

            if heightLimit < imposedHeight || lineLimitSettings.reservesSpace {
                imposedHeight = heightLimit
            }
        }

        return SIMD2(width, imposedHeight)
    }

    /// One reusable `Pango` per text widget (its layout is reused across
    /// measurements; the context is the widget's own, so fonts set through
    /// CSS apply).
    func measurementPango(for widget: Widget) -> Pango {
        if let pango = widget.measurementPango as? Pango { return pango }
        let pango = Pango(for: widget)
        widget.measurementPango = pango
        return pango
    }

    public func createTextView() -> Widget {
        let textView = CustomLabel(string: "")
        textView.horizontalAlignment = .start
        textView.wrap = true
        textView.lineWrapMode = .wordCharacter
        textView.ellipsize = .end
        textView.yalign = 0.0
        return textView
    }

    public func updateTextView(
        _ textView: Widget,
        content: String,
        environment: EnvironmentValues
    ) {
        let textView = textView as! CustomLabel
        if textView.label != content { textView.layoutNeedsHeight = true }
        textView.label = content
        textView.justify =
            switch environment.multilineTextAlignment {
                case .leading:
                    Justification.left
                case .center:
                    Justification.center
                case .trailing:
                    Justification.right
            }

        // Fork: as SwiftUI's truncation mode; a line that doesn't fit is cut at its start,
        // middle or end.
        let ellipsize: EllipsizeMode =
            switch environment.truncationMode {
                case .head: .start
                case .middle: .middle
                case .tail: .end
            }
        if textView.ellipsize != ellipsize {
            textView.ellipsize = ellipsize
            textView.layoutNeedsHeight = true
        }

        textView.selectable = environment.isTextSelectionEnabled
        let previousCSS = textView.css
        textView.css.set(properties: Self.cssProperties(for: environment), clear: true)
        if textView.css != previousCSS { textView.layoutNeedsHeight = true }
    }
}

struct TextMeasurementKey: Hashable {
    var text: String
    var style: String
    var lineLimit: String?
    var truncationMode: Text.TruncationMode
    var proposedWidth: Int?
    var proposedHeight: Int?
}

final class TextMeasurementCache {
    var entries: [TextMeasurementKey: SIMD2<Int>] = [:]
}
