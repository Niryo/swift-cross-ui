import CGtk
import Gtk
@_spi(Backends) import SwiftCrossUI

extension GtkBackend: BackendFeatures.Widgets {
    public typealias Widget = Gtk.Widget

    public var defaultPaddingAmount: Int { 10 }

    public func show(widget: Widget) {
        widget.show()
    }

    public func tag(widget: Widget, as tag: String) {
        widget.tag(as: tag)
    }

    public func naturalSize(of widget: Widget) -> SIMD2<Int> {
        // Fork change: a named icon's natural size is its pixel size. Measuring
        // it the general way toggles the size request (two queued resizes) on
        // every layout probe.
        if let image = widget as? Gtk.Image, image.pixelSize > 0, image.iconName != nil {
            return SIMD2(image.pixelSize, image.pixelSize)
        }
        let currentSize = widget.getSizeRequest()
        widget.setSizeRequest(width: -1, height: -1)
        let (width, height) = widget.getNaturalSize()
        widget.setSizeRequest(width: currentSize.width, height: currentSize.height)
        return SIMD2(width, height)
    }

    public func setSize(of widget: Widget, to size: SIMD2<Int>) {
        // Fork: animated size changes (see SwiftCrossUI's Animator).
        let target = SIMD2<Double>(size)
        let current = widget.getSizeRequest()
        if let animation = Animator.active, !freshWidgets.contains(ObjectIdentifier(widget)),
            current.width >= 0, current.height >= 0
        {
            let from = SIMD2<Double>(Double(current.width), Double(current.height))
            if from != target || Animator.target(of: widget, .size) != nil {
                Animator.animate(widget, .size, from: from, to: target, animation: animation) { value in
                    // Up, as layout sizes round (see `setPosition`).
                    let rounded = SIMD2<Int>(value.rounded(.up))
                    widget.setSizeRequest(width: max(rounded.x, 0), height: max(rounded.y, 0))
                }
                return
            }
        }
        if let animating = Animator.target(of: widget, .size) {
            // A running animation already heads there; otherwise this update wins.
            if animating == target { return }
            Animator.cancel(widget, .size)
        }
        widget.setSizeRequest(width: size.x, height: size.y)
    }
}
