import Foundation
import ObservationPolyfillCore

/// This protocol can be adopted by classes responsible for handling part of the stateful hierarchy. It makes
/// it easy to automatically update the view when observable models change.
///
/// The most important rule: Every computation of a `body` property MUST be performed inside a call to
/// ``observe(with:_:)``. For example:
///
///     let body = self.observe(in: backend) { view.body }
///     // Use `body`
///
/// Then, ``viewModelDidChange(backend:)`` will automatically be called the next time a view
/// model conforming to `Observable` and used inside the `body` computation changes.
///
/// - Important: `self` MUST only be used to observe a single view because
/// ``viewModelDidChange(backend:)`` will only be called for the most recent call to
/// ``observe(with:_:)`` in order to prevent duplicate view updates.
@MainActor
protocol ModelObserver: AnyObject, Sendable {
    /// Used by the ``ModelObserver`` protocol to prevent duplicate view updates.
    var currentViewModelObservationID: UInt64? { get set }

    /// This method is called at most once after a call to `observe()` if an object conforming to
    /// `Observable` used in the `computation` closure of the last call to ``observe(with:_:)``
    /// has changed.
    ///
    /// When this method has been called, it will not be called again until the next call to
    /// ``observe(with:_:)``.
    ///
    /// - Parameter backend: The backend passed to the last call to ``observe(with:_:)``.
    func viewModelDidChange<Backend: BaseAppBackend>(backend: Backend)
}

extension ModelObserver {
    /// Performs a computation and tracks accesses to properties of objects conforming to
    /// `Observable` inside the computation. The next time one of those properties changes,
    /// ``viewModelDidChange(backend:)`` will be called.
    ///
    /// If this method is called multiple times, only the last call will be tracked. The reason is that view
    /// updates may be caused by other triggers. If all of those would be tracked, view updates would
    /// multiply.
    ///
    /// - Parameters:
    ///   - backend: The backend used to schedule calls to
    ///     ``viewModelDidChange(backend:)`` on the main thread. A strong reference will be
    ///     held until that call has been made.
    ///   - computation: The computation to be tracked. Usually, accesses to a view's `body`
    ///     property will be encapsulated in this closure.
    /// - Returns: The result of the computation.
    func observe<Backend: BaseAppBackend, Result>(
        with backend: Backend,
        _ computation: () -> Result
    ) -> Result {
        // Fork change: a counter instead of UUID() (which costs a getrandom
        // syscall per observed layout).
        let observationTrackingID = ObservationIDs.next()
        self.currentViewModelObservationID = observationTrackingID
        return ObservationPolyfillCore.withObservationTracking {
            computation()
        } onChange: { [backend, weak self] in
            backend.runInMainThread {
                guard
                    self?.currentViewModelObservationID == observationTrackingID
                else { return }
                self?.viewModelDidChange(backend: backend)
            }
        }
    }
}

/// Fork change: cheap, unique observation IDs.
@MainActor
enum ObservationIDs {
    private static var last: UInt64 = 0
    static func next() -> UInt64 {
        last &+= 1
        return last
    }
}

/// Fork change: body-scoped observation.
///
/// Upstream wraps each node's whole `computeLayout` (which lays out the entire
/// subtree) in `withObservationTracking`. Swift merges nested access lists
/// into the enclosing one, so every ancestor up to the window root observed
/// every property any descendant read, and a change in one card re-laid out
/// the whole board. Now a node only tracks reads made while evaluating its
/// own `body` (and closures evaluated on its behalf, like `ForEach` content),
/// as SwiftUI does; descendants track their own reads and propagate size
/// changes upwards through `onResize`.
@MainActor
protocol BodyObserving: AnyObject {
    func trackBody<Result>(_ computation: () -> Result) -> Result
}

@MainActor
public enum BodyTracking {
    static var current: (any BodyObserving)?

    /// Evaluates `computation` (a `body` or a content closure), recording its
    /// observable reads against the node currently being laid out.
    public static func track<Result>(_ computation: () -> Result) -> Result {
        guard let current else { return computation() }
        return current.trackBody(computation)
    }

    static func withCurrent<Result>(_ observer: any BodyObserving, _ work: () -> Result) -> Result {
        let previous = current
        current = observer
        defer { current = previous }
        return work()
    }
}

/// Fork change: bumped by window-wide changes (the window environment), which
/// invalidate every node's cached layout.
@MainActor
public enum DataGeneration {
    public private(set) static var current: UInt64 = 1
    public static func bump() { current &+= 1 }
}

/// Fork change: per-node layout invalidation.
///
/// A node is re-laid out only when its body's inputs changed (an observed
/// property or `@State`, or a new view from a parent whose own inputs
/// changed) or a descendant changed size. A parent re-laid out only because a
/// child resized produces the same child views, so its other children reuse
/// their layouts (and cached probe results) and skip their commits. This is
/// what SwiftUI gets from comparing views; SwiftCrossUI's closure-holding
/// modifiers can't be compared, so the fork tracks where changes come from.
@MainActor
public enum LayoutContext {
    /// While a node lays out its children: the version of the views it
    /// passes down. A child that already saw this version gets an equal view.
    public static var parentVersion: UInt64 = 0

    /// Passed to `onResize` by a descendant that re-laid out without changing
    /// size at its current proposal: ancestors drop cached probe results.
    public static let invalidationSignal = ViewSize(.nan, .nan)

    /// While a parent's commit lays its subtree out again at a size of its own choosing (a
    /// frame filling its clamped size): the nodes below don't take that proposal for the one
    /// their parents' layouts give them.
    public static var isPinnedRelayout = false

    /// A fresh version: the views passed down may all be different.
    public static func newVersion() -> UInt64 { ObservationIDs.next() }
}
