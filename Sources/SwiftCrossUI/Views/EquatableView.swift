/// Fork: SwiftUI's `EquatableView`. When its parent's body runs again and passes an equal
/// content (in an equivalent environment), the content's subtree keeps its layouts instead of
/// being laid out again. Its own state and observations still update it.
public struct EquatableView<Content: View & Equatable>: View, EquatableBoundary {
    public var content: Content

    public init(content: Content) {
        self.content = content
    }

    public var body: some View {
        content
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.content == rhs.content
    }
}

/// Fork: a view whose node stays clean when its parent passes a copy it can reuse.
protocol EquatableBoundary: Equatable {
    /// Whether the node can keep `previous`, the view it was last laid out with, and its layouts.
    func canReuse(previous: Any) -> Bool
}

extension EquatableBoundary {
    func canReuse(previous: Any) -> Bool {
        (previous as? Self) == self
    }
}
