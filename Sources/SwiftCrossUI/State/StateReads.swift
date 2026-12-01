/// Fork: a state's storage, which counts its changes.
protocol StateChangeCounting: AnyObject {
    var changeCount: UInt64 { get }
}

/// Fork: the states a subtree's bodies read, and how many changes of each they saw. A body can
/// read its ancestors' states through the closures they pass down (a list's rows built by its
/// owner), which SwiftCrossUI doesn't observe: a change to one lays its owner out again, and
/// every row with it. ``StateReadBoundary`` keeps a row whose reads all still hold.
public final class StateReadRecorder {
    private var reads: [ObjectIdentifier: (storage: any StateChangeCounting, seen: UInt64)] = [:]
    /// The recorder of an enclosing boundary, which depends on everything this one does.
    weak var parent: StateReadRecorder?

    public init() {}

    func record(_ storage: any StateChangeCounting) {
        reads[ObjectIdentifier(storage)] = (storage, storage.changeCount)
        parent?.record(storage)
    }

    /// Whether none of the states read has changed since.
    var isUnchanged: Bool {
        reads.values.allSatisfy { $0.storage.changeCount == $0.seen }
    }

    /// Forgets the reads, before the subtree is laid out again and reads anew.
    func reset() {
        reads.removeAll(keepingCapacity: true)
    }

    /// Adds `other`'s reads: a nested boundary's subtree kept its layouts without reading again.
    func absorb(_ other: StateReadRecorder) {
        for (key, read) in other.reads where reads[key] == nil {
            reads[key] = read
        }
        parent?.absorb(other)
    }
}

/// Fork: the recorder of the node laying out, set from its environment.
enum StateReads {
    nonisolated(unsafe) static var current: StateReadRecorder?

    static func record(_ storage: any StateChangeCounting) {
        current?.record(storage)
    }
}

extension EnvironmentValues {
    /// Fork: where the bodies below record the states they read (see ``StateReadBoundary``).
    @Entry var stateReadRecorder: StateReadRecorder? = nil
}

/// Fork: builds `content` and keeps its subtree, unlaid-out, while its parent passes an equal
/// `key`, the environment is equivalent and no state read while building or laying out the
/// content has changed. `key` must hold every value `content` takes from its parent other than
/// states: the parent's locals (such as the item a row shows) and plain stored properties.
/// Building the content here, rather than in the parent, records the states the parent's
/// helper functions read while they build it.
public struct StateReadBoundary<Key: Equatable, Content: View>: View, EquatableBoundary {
    public var key: Key
    public var content: () -> Content
    @State private var recorder = StateReadRecorder()
    @Environment(\.stateReadRecorder) private var enclosingRecorder

    public init(key: Key, @ViewBuilder content: @escaping () -> Content) {
        self.key = key
        self.content = content
    }

    public var body: some View {
        recorder.parent = enclosingRecorder
        let enclosing = StateReads.current
        StateReads.current = recorder
        let built = content()
        StateReads.current = enclosing
        return built.environment(\.stateReadRecorder, recorder)
    }

    func canReuse(previous: Any) -> Bool {
        guard let previous = previous as? Self else { return false }
        let recorder = previous.recorder
        guard previous.key == key, recorder.isUnchanged else {
            // Laid out again: the content is built anew and every body below it runs (their
            // parent's version changes), so the reads are recorded afresh.
            recorder.reset()
            return false
        }
        StateReads.current?.absorb(recorder)
        return true
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.key == rhs.key
    }
}
