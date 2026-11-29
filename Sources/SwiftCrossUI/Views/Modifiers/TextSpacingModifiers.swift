extension View {
    /// Fork: adds `tracking` points between the characters of the text inside this view, as
    /// SwiftUI's `tracking(_:)`.
    public func tracking(_ tracking: Double) -> some View {
        EnvironmentModifier(self) { environment in
            environment.with(\.textTracking, tracking)
        }
    }

    /// Fork: adds `spacing` points between the lines of wrapped text inside this view, as
    /// SwiftUI's `lineSpacing(_:)`.
    public func lineSpacing(_ spacing: Double) -> some View {
        EnvironmentModifier(self) { environment in
            environment.with(\.textLineSpacing, spacing)
        }
    }
}
