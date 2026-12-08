/// Fork: a custom layout's subviews, as SwiftUI's `Layout` sees them.
///
/// SwiftUI hands a custom layout the flattened children of its content: a `ForEach` gives one
/// subview per element, and a tuple, `Group`, `if`/`else`, optional or `AnyView` gives its
/// children rather than one view of them. Here those containers stack their children
/// themselves, so a layout built on ``LayoutSystem/LayoutableChild``s saw a `ForEach` (or an `if`
/// holding one) as a single child.
///
/// While a custom layout collects its subviews it passes a session down the environment. The
/// views that SwiftUI flattens (``FlatLayoutTransparent``) then lay out nothing: each one records
/// its children as a group, and every other view registers itself as one subview, a leaf, and
/// doesn't lay out either. The layout measures and places the leaves; when it commits, each
/// group places its children's widgets where the layout put the leaves, sizing its own widget
/// to the box around them, so the widget tree stays as it was. Views laid out without a session
/// (every view outside a custom layout's own children) take none of these paths.
@_spi(Backends) @MainActor
public final class FlatLayoutSession {
    /// Where the layout put a leaf, in the layout's coordinates.
    public struct Frame: Equatable, Sendable {
        public var x: Int
        public var y: Int
        public var width: Int
        public var height: Int

        public init(x: Int, y: Int, width: Int, height: Int) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    final class Group {
        /// One per child, in order: nil for a child that showed nothing (an empty view).
        var entries: [Entry?] = []
        /// The box around the group's leaves, once frames are set; nil while it has none.
        var frame: Frame??
    }

    enum Entry {
        case leaf(Int)
        case group(Group)
    }

    /// The registered leaves, by registration order. A node that re-registers (an `AnyView`
    /// whose child changed type) leaves an earlier leaf unreferenced, so ``leaves`` reads the
    /// tree instead.
    private var registered: [LayoutSystem.LayoutableChild] = []
    private var frames: [Int: Frame] = [:]
    private var groups: [ObjectIdentifier: Group] = [:]
    private var slot: Entry?
    private var rootEntries: [Entry?] = []
    private var leafOrder: [Int] = []
    /// Lays the custom layout out again, as a leaf's resize would.
    let rootOnResize: @MainActor (ViewSize) -> Void

    private init(rootOnResize: @escaping @MainActor (ViewSize) -> Void) {
        self.rootOnResize = rootOnResize
    }

    /// Collects the subviews of a custom layout whose own layoutable children are `children`.
    /// `environment` is the one the layout lays its children out with.
    public static func collect(
        children: [LayoutSystem.LayoutableChild],
        proposedSize: ProposedViewSize,
        environment: EnvironmentValues
    ) -> FlatLayoutSession {
        let session = FlatLayoutSession(rootOnResize: environment.onResize)
        let collecting = environment.with(\.flatLayoutSession, session)
        session.rootEntries = children.map { child in
            session.collect { _ = child.computeLayout(proposedSize: proposedSize, environment: collecting) }
        }
        var order: [Int] = []
        func walk(_ entry: Entry?) {
            switch entry {
                case .leaf(let index): order.append(index)
                case .group(let group): group.entries.forEach(walk)
                case nil: break
            }
        }
        session.rootEntries.forEach(walk)
        session.leafOrder = order
        return session
    }

    /// The layout's subviews in content order. Each lays its view out with the environment its
    /// container would have given it; the caller's environment only says whether it's a probe.
    public var leaves: [LayoutSystem.LayoutableChild] {
        leafOrder.map { registered[$0] }
    }

    /// Records where the layout put leaf `index` (of ``leaves``), before the layout commits.
    public func setFrame(_ frame: Frame, ofLeaf index: Int) {
        frames[leafOrder[index]] = frame
    }

    /// Where the layout's child `index` goes in the layout's own widget: its leaf's frame, or
    /// the box around its group's leaves.
    public func origin(ofChild index: Int) -> SIMD2<Int>? {
        guard index < rootEntries.count, let frame = frame(of: rootEntries[index]) else { return nil }
        return SIMD2(frame.x, frame.y)
    }

    func collect(_ body: () -> Void) -> Entry? {
        let enclosing = slot
        slot = nil
        body()
        let entry = slot
        slot = enclosing
        return entry
    }

    func registerLeaf(_ child: LayoutSystem.LayoutableChild) {
        registered.append(child)
        slot = .leaf(registered.count - 1)
    }

    /// Records a flattened container's children as a group, laying out none of them.
    func layOutGroup(
        _ children: any ViewGraphNodeChildren,
        count: Int,
        collectChild: (Int) -> Void
    ) -> ViewLayoutResult {
        let group = Group()
        group.entries = (0..<count).map { index in collect { collectChild(index) } }
        groups[ObjectIdentifier(children as AnyObject)] = group
        slot = .group(group)
        return .leafView(size: .zero)
    }

    /// Commits a flattened container's children and places their widgets (child `index` at
    /// `index` in `widget`) where the layout put them.
    func commitGroup<Backend: BaseAppBackend>(
        _ children: any ViewGraphNodeChildren,
        widget: Backend.Widget,
        backend: Backend,
        count: Int,
        commitChild: (Int) -> Void
    ) {
        guard let group = groups[ObjectIdentifier(children as AnyObject)] else {
            for index in 0..<count { commitChild(index) }
            return
        }
        let box = frame(of: .group(group))
        for index in 0..<count {
            commitChild(index)
            guard index < group.entries.count, let frame = frame(of: group.entries[index]) else { continue }
            let position = SIMD2(frame.x - (box?.x ?? 0), frame.y - (box?.y ?? 0))
            backend.setPosition(ofChildAt: index, in: widget, to: position)
        }
        backend.setSize(of: widget, to: SIMD2(box?.width ?? 0, box?.height ?? 0))
    }

    private func frame(of entry: Entry?) -> Frame? {
        switch entry {
            case .leaf(let index):
                return frames[index]
            case .group(let group):
                if let frame = group.frame { return frame }
                let boxes = group.entries.compactMap(frame(of:))
                var frame: Frame?
                if let first = boxes.first {
                    var minX = first.x, minY = first.y
                    var maxX = first.x + first.width, maxY = first.y + first.height
                    for box in boxes.dropFirst() {
                        minX = min(minX, box.x)
                        minY = min(minY, box.y)
                        maxX = max(maxX, box.x + box.width)
                        maxY = max(maxY, box.y + box.height)
                    }
                    frame = Frame(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                }
                group.frame = .some(frame)
                return frame
            case nil:
                return nil
        }
    }
}

/// Fork: a view a custom layout sees through to its children (see ``FlatLayoutSession``), as
/// SwiftUI's layouts see through tuples, `Group`, `ForEach`, conditionals and `AnyView`. A
/// composite may adopt it when its body is such a view and it keeps the default layout
/// methods: its body then records its children for the layout.
public protocol FlatLayoutTransparent {}

