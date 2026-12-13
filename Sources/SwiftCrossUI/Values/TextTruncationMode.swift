extension Text {
    /// Fork: where a line of text that doesn't fit is cut short and marked with an ellipsis
    /// (SwiftUI's `Text.TruncationMode`).
    public enum TruncationMode: Hashable, Sendable {
        /// The start of the line is cut.
        case head
        /// The middle of the line is cut, keeping both ends.
        case middle
        /// The end of the line is cut.
        case tail
    }
}
