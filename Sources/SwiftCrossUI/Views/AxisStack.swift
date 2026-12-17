/// The direction in which an ``AxisStack`` arranges its children.
public enum StackAxis {
    case horizontal
    case vertical
    case depth
}

/// A stack whose axis can change without replacing its children.
public struct AxisStack<Content: View>: View {

    public var body: Content
    private let axis: StackAxis
    private let alignment: Alignment
    private let spacing: Int?

    public init(
        axis: StackAxis,
        alignment: Alignment = .center,
        spacing: Int? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.axis = axis
        self.alignment = alignment
        self.spacing = spacing
        body = content()
    }

    private var stack: any View {
        switch axis {
        case .horizontal: HStack(alignment: alignment.vertical, spacing: spacing) { return body }
        case .vertical: VStack(alignment: alignment.horizontal, spacing: spacing, content: body)
        case .depth: ZStack(alignment: alignment, content: body)
        }
    }

    public func asWidget<Backend: BaseAppBackend>(
        _ children: any ViewGraphNodeChildren,
        backend: Backend
    ) -> Backend.Widget {
        stack.asWidget(children, backend: backend)
    }

    public func computeLayout<Backend: BaseAppBackend>(
        _ widget: Backend.Widget,
        children: any ViewGraphNodeChildren,
        proposedSize: ProposedViewSize,
        environment: EnvironmentValues,
        backend: Backend
    ) -> ViewLayoutResult {
        stack.computeLayout(
            widget, children: children, proposedSize: proposedSize,
            environment: environment, backend: backend
        )
    }

    public func commit<Backend: BaseAppBackend>(
        _ widget: Backend.Widget,
        children: any ViewGraphNodeChildren,
        layout: ViewLayoutResult,
        environment: EnvironmentValues,
        backend: Backend
    ) {
        stack.commit(
            widget, children: children, layout: layout,
            environment: environment, backend: backend
        )
    }
}
