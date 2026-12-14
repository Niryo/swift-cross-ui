import CGtk
import Gtk
import GtkCHelpers
@_spi(Backends) import SwiftCrossUI

extension GtkBackend: BackendFeatures.GenericContainers {
    public func createContainer() -> Widget {
        // Fork: never the target of a click itself, so a container over other views passes
        // clicks through to them.
        return Fixed(fixed: gtk_passthrough_fixed_new())
    }

    public func removeAllChildren(of container: Widget) {
        let container = container as! Fixed
        container.removeAllChildren()
    }

    public func insert(_ child: Widget, into container: Widget, at index: Int) {
        let container = container as! Fixed
        container.put(child, index: index, x: 0, y: 0)
        // Fork: a view inserted by an animated update fades in, and its first
        // size/position aren't animated (it has no previous geometry).
        freshWidgets.insert(ObjectIdentifier(child))
        // Only the root of an inserted subtree fades (nested fades multiply).
        if let animation = Animator.active, !freshWidgets.contains(ObjectIdentifier(container)) {
            child.opacity = 0
            Animator.animate(child, .opacity, from: SIMD2(0, 0), to: SIMD2(1, 1), animation: animation) { value in
                child.opacity = min(max(value.x, 0), 1)
            }
        }
    }

    public func swap(childAt firstIndex: Int, withChildAt secondIndex: Int, in container: Widget) {
        // Gtk.Fixed doesn't let us rearrange children, so we just swap them in
        // our own list so that at least everything works on the SCUI side. The
        // only side effect of this approach is that overlapping widgets may
        // end up with unexpected z ordering. If that becomes an issue we may
        // have to make a custom replacement for Gtk.Fixed.
        let container = container as! Fixed
        container.children.swapAt(firstIndex, secondIndex)
    }

    public func setPosition(ofChildAt index: Int, in container: Widget, to position: SIMD2<Int>) {
        let container = container as! Fixed
        let child = container.children[index]
        let target = SIMD2<Double>(position)
        // Fork: animated position changes (see SwiftCrossUI's Animator).
        if freshWidgets.remove(ObjectIdentifier(child)) == nil, let animation = Animator.active {
            let from = container.position(of: child)
            if from != target || Animator.target(of: child, .position) != nil {
                // Down, as layout positions round (and sizes up), so a child whose position
                // and size animate together never ends a pixel past its parent mid-animation.
                Animator.animate(child, .position, from: from, to: target, animation: animation) { value in
                    container.move(child, x: value.x.rounded(.down), y: value.y.rounded(.down))
                }
                return
            }
        }
        if let animating = Animator.target(of: child, .position) {
            if animating == target { return }
            Animator.cancel(child, .position)
        }
        container.move(child, x: Double(position.x), y: Double(position.y))
    }

    public func remove(childAt index: Int, from container: Widget) {
        let container = container as! Fixed
        let child = container.children[index]
        container.remove(child)
    }
}
