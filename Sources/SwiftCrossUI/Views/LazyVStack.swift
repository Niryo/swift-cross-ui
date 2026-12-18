import Foundation

extension EnvironmentValues {
    @Entry var lazyStackViewportHeight: Double? = nil
    @Entry var lazyStackViewportOffset: Double = 0
}

// Fork addition: a lazily materialized vertical stack.
//
// Only rows overlapping the scroll view's visible rect (plus a margin) get
// view graph nodes and widgets; the rest are estimated (average measured
// height, or `estimatedRowHeight`). Rows that scroll away are hidden but keep
// their nodes, so their `@State` survives. Scrolling re-runs this view's
// layout through its node's resize hook; rows already laid out are clean and
// reuse their layouts. Needs a backend that implements
// ``LazyStackViewportSupport`` (GTK does); others materialize every row.
//
// Limitations: vertical only, content must be a single `ForEach` with an ID
// key path, positions shift when estimated heights get measured, and
// materialized rows are never destroyed.

/// Backend support for lazy stacks: where a widget is visible inside its
/// enclosing scroll view, and when that changes.
@MainActor
public protocol LazyStackViewportSupport {
    associatedtype LazyWidget
    /// The visible vertical range of `widget`, in its own coordinates
    /// (`offset` = how far its top is scrolled out of view), or nil if it
    /// isn't laid out inside a scroll view yet.
    func visibleRange(of widget: LazyWidget) -> (offset: Double, height: Double)?
    /// Calls `action` whenever the enclosing scroll view scrolls (at most one
    /// registration per widget).
    func observeScrolling(of widget: LazyWidget, _ action: @escaping @MainActor ((offset: Double, height: Double)) -> Void) -> Bool
    func setRowVisible(_ widget: LazyWidget, _ visible: Bool)
    /// Keep native keyboard and accessibility traversal in data order.
    func orderRows(_ rows: [LazyWidget], in widget: LazyWidget)
}

extension LazyStackViewportSupport {
    public func orderRows(_ rows: [LazyWidget], in widget: LazyWidget) {}
}

public struct LazyVStack<Items: RandomAccessCollection, ID: Hashable, Row: View>: TypeSafeView, View {
    var content: ForEach<Items, ID, Row>
    var alignment: HorizontalAlignment
    var spacing: Double
    var estimatedRowHeight: Double
    /// Extra height materialized above and below the visible range.
    var margin: Double

    public var body = EmptyView()

    public init(
        alignment: HorizontalAlignment = .center,
        spacing: Int = 8,
        estimatedRowHeight: Double = 100,
        margin: Double = 400,
        content: () -> ForEach<Items, ID, Row>
    ) {
        self.content = content()
        self.alignment = alignment
        self.spacing = Double(spacing)
        self.estimatedRowHeight = estimatedRowHeight
        self.margin = margin
    }

    func children<Backend: BaseAppBackend>(
        backend: Backend,
        snapshots: [ViewGraphSnapshotter.NodeSnapshot]?,
        environment: EnvironmentValues
    ) -> LazyVStackChildren<ID, Row> {
        LazyVStackChildren()
    }

    func asWidget<Backend: BaseAppBackend>(
        _ children: LazyVStackChildren<ID, Row>,
        backend: Backend
    ) -> Backend.Widget {
        backend.createContainer()
    }

    func computeLayout<Backend: BaseAppBackend>(
        _ widget: Backend.Widget,
        children: LazyVStackChildren<ID, Row>,
        proposedSize: ProposedViewSize,
        environment: EnvironmentValues,
        backend: Backend
    ) -> ViewLayoutResult {
        guard let idKeyPath = content.idKeyPath else {
            fatalError("LazyVStack needs a ForEach with an id key path")
        }
        let elements = content.elements
        // Offset pages can overlap if new rows arrive while scrolling. Equal IDs still
        // need distinct widget positions, while the first occurrence keeps its state.
        var occurrences: [ID: Int] = [:]
        let ids = elements.map { element in
            let id = element[keyPath: idKeyPath]
            let occurrence = occurrences[id, default: 0]
            occurrences[id] = occurrence + 1
            return LazyStackRowKey(id: id, occurrence: occurrence)
        }
        if children.elementOrder != ids {
            children.elementOrder = ids
            children.nativeOrderNeedsUpdate = true
        }

        // Drop rows whose elements are gone.
        let live = Set(ids)
        for (index, id) in children.order.enumerated().reversed() where !live.contains(id) {
            backend.remove(childAt: index, from: widget)
            children.order.remove(at: index)
            children.nodes[id] = nil
            children.heights[id] = nil
            children.widths[id] = nil
        }
        children.reindex()

        let visible: ClosedRange<Double>
        if let range = Self.visibleRange(of: widget, backend: backend) {
            visible = (range.offset - margin)...(range.offset + range.height + margin)
        } else if backend is any LazyStackViewportSupport,
                  let height = environment.lazyStackViewportHeight {
            // Before the first GTK allocation the enclosing scroll view knows its proposal.
            let offset = environment.lazyStackViewportOffset
            visible = (-offset - margin)...(height - offset + margin)
        } else {
            visible = -.infinity ... .infinity
        }
        let rowProposal = ProposedViewSize(proposedSize.width, nil)
        let isViewportProbe = environment.allowLayoutCaching && environment.lazyStackViewportHeight != nil
            && backend is any LazyStackViewportSupport
        if !environment.allowLayoutCaching, children.measuredWidth != rowProposal.width {
            children.heights.removeAll(keepingCapacity: true)
            children.widths.removeAll(keepingCapacity: true)
            children.measuredWidth = rowProposal.width
        }
        let measured = children.heights.values
        let estimate = measured.isEmpty ? estimatedRowHeight : measured.reduce(0, +) / Double(measured.count)
        // The same environment a VStack gives its children.
        let rowEnvironment = environment
            .with(\.layoutOrientation, .vertical)
            .with(\.layoutAlignment, alignment.asStackAlignment)
            .with(\.layoutSpacing, Int(spacing))
            .with(\.usesZStackLayout, false)

        var y = 0.0
        var width = 0.0
        var placed: [(id: LazyStackRowKey<ID>, y: Double)] = []
        var childResults: [ViewLayoutResult] = []
        for (offset, element) in elements.enumerated() {
            let id = ids[offset]
            let height = children.heights[id] ?? estimate
            // Measuring an unmounted row during a probe would create its widgets even
            // if the final viewport never asks for that row.
            if y + height >= visible.lowerBound, y <= visible.upperBound,
               !isViewportProbe || children.nodes[id] != nil {
                let view = BodyTracking.track { content.child(element) }
                let node: AnyViewGraphNode<Row>
                if let existing = children.nodes[id] {
                    node = existing
                } else {
                    node = AnyViewGraphNode(for: view, backend: backend, environment: rowEnvironment)
                    children.nodes[id] = node
                    children.order.append(id)
                    children.index[id] = children.order.count - 1
                    backend.insert(node.widget.into(), into: widget, at: children.order.count - 1)
                    children.nativeOrderNeedsUpdate = true
                }
                let result = node.computeLayout(with: view, proposedSize: rowProposal, environment: rowEnvironment)
                if !environment.allowLayoutCaching {
                    children.heights[id] = result.size.height
                    children.widths[id] = result.size.width
                }
                width = max(width, result.size.width)
                placed.append((id, y))
                childResults.append(result)
                y += result.size.height
            } else {
                y += height
            }
            if offset < elements.count - 1 { y += spacing }
        }
        if !environment.allowLayoutCaching {
            children.placed = placed
            width = max(width, children.widths.values.max() ?? 0)
        }

        if isViewportProbe, let proposedWidth = rowProposal.width, proposedWidth.isFinite {
            width = max(width, proposedWidth)
        }

        return ViewLayoutResult(
            size: ViewSize(width, y),
            childResults: childResults
        )
    }

    func commit<Backend: BaseAppBackend>(
        _ widget: Backend.Widget,
        children: LazyVStackChildren<ID, Row>,
        layout: ViewLayoutResult,
        environment: EnvironmentValues,
        backend: Backend
    ) {
        backend.setSize(of: widget, to: layout.size.vector)
        if children.nativeOrderNeedsUpdate {
            Self.orderRows(children.elementOrder.compactMap { children.nodes[$0]?.widget },
                           in: widget, backend: backend)
            children.nativeOrderNeedsUpdate = false
        }
        let shown = Set(children.placed.map(\.id))
        for id in children.order where !shown.contains(id) {
            if let node = children.nodes[id] {
                Self.setRowVisible(node.widget.into() as Backend.Widget, false, backend: backend)
            }
        }
        for row in children.placed {
            guard let node = children.nodes[row.id], let index = children.index[row.id] else { continue }
            let size = node.commit().size
            Self.setRowVisible(node.widget.into() as Backend.Widget, true, backend: backend)
            let x: Double
            switch alignment {
                case .leading: x = 0
                case .center: x = (layout.size.width - size.width) / 2
                case .trailing: x = layout.size.width - size.width
            }
            backend.setPosition(ofChildAt: index, in: widget, to: SIMD2(Int(x.rounded()), Int(row.y.rounded())))
        }
        children.contentHeight = layout.size.height
        children.viewportBuffer = min(margin / 2, 64)
        if let first = children.placed.first, let last = children.placed.last,
           let lastHeight = children.heights[last.id] {
            children.mountedRange = first.y...(last.y + lastHeight)
        } else {
            children.mountedRange = nil
        }
        if !children.observingScroll {
            let onResize = environment.onResize
            // Keep some overscan mounted while GTK is still applying the adjustment
            // to the widgets' positions. Small moves within it still reuse the rows.
            children.observingScroll = Self.observeScrolling(of: widget, backend: backend) { [weak children] viewport in
                guard let children, children.needsRows(in: viewport) else { return }
                onResize(.zero)
            }
        }
    }

    // Backend capability helpers (no-ops without LazyStackViewportSupport).
    private static func visibleRange<Backend: BaseAppBackend>(
        of widget: Backend.Widget, backend: Backend
    ) -> (offset: Double, height: Double)? {
        func get<B: LazyStackViewportSupport>(_ backend: B) -> (offset: Double, height: Double)? {
            backend.visibleRange(of: widget as! B.LazyWidget)
        }
        guard let backend = backend as? any LazyStackViewportSupport else { return nil }
        return get(backend)
    }

    private static func observeScrolling<Backend: BaseAppBackend>(
        of widget: Backend.Widget, backend: Backend, _ action: @escaping @MainActor ((offset: Double, height: Double)) -> Void
    ) -> Bool {
        func observe<B: LazyStackViewportSupport>(_ backend: B) -> Bool {
            backend.observeScrolling(of: widget as! B.LazyWidget, action)
        }
        guard let backend = backend as? any LazyStackViewportSupport else { return true }
        return observe(backend)
    }

    private static func orderRows<Backend: BaseAppBackend>(
        _ rows: [AnyWidget], in widget: Backend.Widget, backend: Backend
    ) {
        func update<B: LazyStackViewportSupport>(_ backend: B) {
            backend.orderRows(rows.map { $0.into() }, in: widget as! B.LazyWidget)
        }
        if let backend = backend as? any LazyStackViewportSupport { update(backend) }
    }

    private static func setRowVisible<Backend: BaseAppBackend>(
        _ widget: Backend.Widget, _ visible: Bool, backend: Backend
    ) {
        func set<B: LazyStackViewportSupport>(_ backend: B) {
            backend.setRowVisible(widget as! B.LazyWidget, visible)
        }
        guard let backend = backend as? any LazyStackViewportSupport else { return }
        set(backend)
    }
}

struct LazyStackRowKey<ID: Hashable>: Hashable {
    let id: ID
    let occurrence: Int
}

/// The lazily created rows of a ``LazyVStack``.
public final class LazyVStackChildren<ID: Hashable, Row: View>: ViewGraphNodeChildren {
    var nodes: [LazyStackRowKey<ID>: AnyViewGraphNode<Row>] = [:]
    /// Row IDs in the container's child order.
    var order: [LazyStackRowKey<ID>] = []
    var index: [LazyStackRowKey<ID>: Int] = [:]
    var elementOrder: [LazyStackRowKey<ID>] = []
    var nativeOrderNeedsUpdate = false
    var heights: [LazyStackRowKey<ID>: Double] = [:]
    var widths: [LazyStackRowKey<ID>: Double] = [:]
    var measuredWidth: Double?
    /// The rows placed by the last final layout.
    var placed: [(id: LazyStackRowKey<ID>, y: Double)] = []
    var observingScroll = false
    var contentHeight = 0.0
    var viewportBuffer = 0.0
    var mountedRange: ClosedRange<Double>?

    func needsRows(in viewport: (offset: Double, height: Double)) -> Bool {
        let visibleStart = max(0, viewport.offset - viewportBuffer)
        let visibleEnd = min(contentHeight, viewport.offset + viewport.height + viewportBuffer)
        guard visibleStart < visibleEnd else { return false }
        guard let mountedRange else { return true }
        return visibleStart < mountedRange.lowerBound || visibleEnd > mountedRange.upperBound
    }

    func reindex() {
        index = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
    }

    public var widgets: [AnyWidget] {
        order.compactMap { nodes[$0]?.widget }
    }

    public var erasedNodes: [ErasedViewGraphNode] {
        order.compactMap { nodes[$0].map { ErasedViewGraphNode(wrapping: $0) } }
    }
}
