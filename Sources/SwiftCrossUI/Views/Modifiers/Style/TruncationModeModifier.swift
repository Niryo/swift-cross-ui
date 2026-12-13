extension View {
    /// Fork: sets where text that doesn't fit is truncated, as SwiftUI's `truncationMode(_:)`.
    ///
    /// - Parameter mode: The part of a line to cut short.
    public func truncationMode(_ mode: Text.TruncationMode) -> some View {
        environment(\.truncationMode, mode)
    }
}
