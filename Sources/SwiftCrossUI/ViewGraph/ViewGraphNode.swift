import Foundation
import ObservationPolyfillCore
#if os(Linux)
    import Observation
#endif

/// A view graph node storing a view, its widget, and its children (likely a
/// collection of more nodes).
///
/// This is where updates are initiated when a view's state updates, and where state is persisted
/// even when a view gets recomputed by its parent.
@MainActor
public class ViewGraphNode<NodeView: View, Backend: BaseAppBackend>: ModelObserver, BodyObserving, Sendable {
    /// The view's single widget for the entirety of its lifetime in the view graph.
    ///
    public var widget: Backend.Widget {
        _widget!
    }
    /// Only optional because of some initialisation order requirements. Private and wrapped to
    /// hide this inconvenient detail.
    private var _widget: Backend.Widget?
    /// The view's children (usually just contains more view graph nodes, but can handle extra logic
    /// such as figuring out how to update variable length array of children efficiently).
    ///
    /// It's type-erased because otherwise complex implementation details would
    /// be forced to the user or other compromises would have to be made. I
    /// believe that this is the best option with Swift's current generics landscape.
    public var children: any ViewGraphNodeChildren {
        get {
            _children!
        }
        set {
            _children = newValue
        }
    }
    /// Only optional because of some initialisation order requirements. Private and wrapped to
    /// hide this inconvenient detail.
    private var _children: (any ViewGraphNodeChildren)?
    /// A copy of the view itself (from the latest computed body of its parent).
    public var view: NodeView
    /// The backend used to create the view's widget.
    public var backend: Backend

    /// The view's most recently computed layout. Doesn't include cached layouts,
    /// as this is the layout that is currently 'ready to commit'.
    public var currentLayout: ViewLayoutResult?
    /// A cache of update results keyed by the proposed size they were for. Gets
    /// cleared before the results' sizes become invalid.
    var resultCache: [ProposedViewSize: ViewLayoutResult]
    /// The most recent size proposed by the parent view. Used when updating the wrapped
    /// view as a result of a state change rather than the parent view updating. Proposals
    /// that get cached responses don't update this size, as this size should stay in sync
    /// with currentLayout.
    private(set) var lastProposedSize: ProposedViewSize
    /// Fork: per-node invalidation (see ``LayoutContext``).
    /// The inputs of this view's body (its observed data, its `@State`, or the
    /// view value its parent passes in) may have changed since the last layout.
    private var inputsDirty = true
    /// A descendant changed size, so this node's cached layouts are stale even
    /// though its own body would produce the same children.
    private var layoutDirty = true
    /// ``DataGeneration`` at the last layout (bumped by window-wide changes).
    private var epoch: UInt64 = 0
    /// Whether `currentLayout` is a final (non-probing) layout, and whether the
    /// subtree has been committed since it was computed.
    private var currentLayoutIsFinal = false
    /// Fork: the proposal and environment of the last layout that wasn't a caching probe, so a
    /// commit after a later probe (which replaced `currentLayout`) can lay out for real again.
    private var lastFinalProposal: ProposedViewSize?
    private var lastFinalEnvironment: EnvironmentValues?
    /// Fork: the proposal and resulting size of the last final layout the parent asked for (one
    /// passing a view). The parent's commit can lay this node out again at another proposal (a
    /// frame gives its child the clamped size), and a bottom-up update then sees only that one.
    private var parentProposal: ProposedViewSize?
    private var parentProposalSize: ViewSize?
    private var committedCurrentLayout = false
    private var reusedFinalLayout = false
    /// Fork: the proposal the subtree's widgets were last committed at, whether a layout that
    /// laid the subtree out (and changed its descendants' current layouts) ran since, and
    /// whether `currentLayout` came from the cache at a proposal the subtree isn't committed
    /// at, so a commit has to lay it out for real first.
    private var committedProposal: ProposedViewSize?
    private var laidOutSinceCommit = false
    private var needsLayoutBeforeCommit = false
    /// Fork: the proposals whose `resultCache` entry a final layout computed. A probe's result
    /// can differ from a final one (a scroll view probed at zero, a geometry reader), so only
    /// these are reused as final layouts.
    private var finalResultProposals: Set<ProposedViewSize> = []
    /// The version of the child views this node's body produces: renewed
    /// whenever it's laid out with changed inputs.
    private var outputVersion: UInt64 = 0
    /// The parent output version this node's view last came from.
    private var seenParentVersion: UInt64 = .max

    /// Fork: changes to this view's own states, and how many of them its body last saw.
    private var stateChanges: UInt64 = 0
    private var stateChangesLaidOut: UInt64 = 0

    /// Whether the widget has had its first update yet.
    private var hasHadFirstUpdate = false

    /// A cancellable handle to the view's state property observations.
    private var cancellables: [Cancellable]

    /// The environment most recently provided by this node's parent.
    private var parentEnvironment: EnvironmentValues

    /// The dynamic property updater for this view.
    private var dynamicPropertyUpdater: DynamicPropertyUpdater<NodeView>

    /// Used by the ``ModelObserver`` protocol to prevent duplicate view updates.
    var currentViewModelObservationID: UInt64?

    /// Creates a node for a given view while also creating the nodes for its children, creating
    /// the view's widget, and starting to observe its state for changes.
    public init(
        for nodeView: NodeView,
        backend: Backend,
        snapshot: ViewGraphSnapshotter.NodeSnapshot? = nil,
        environment: EnvironmentValues
    ) {
        self.backend = backend
        LayoutStats.liveNodes += 1

        // Restore node snapshot if present.
        self.view = nodeView
        snapshot?.restore(to: view)

        // First create the view's child nodes and widgets
        let childSnapshots = snapshot.map { snapshot in
            snapshot.isValid(for: NodeView.self) ? snapshot.children : [snapshot]
        }

        currentLayout = nil
        resultCache = [:]
        lastProposedSize = .zero
        parentEnvironment = environment
        cancellables = []

        dynamicPropertyUpdater = DynamicPropertyUpdater(for: nodeView)

        let viewEnvironment = updateEnvironment(environment)

        dynamicPropertyUpdater.update(view, with: viewEnvironment, previousValue: nil)

        currentViewModelObservationID = ObservationIDs.next()
        self.children = BodyTracking.withCurrent(self) {
            view.children(
                backend: backend,
                snapshots: childSnapshots,
                environment: viewEnvironment
            )
        }

        // Then create the widget for the view itself
        let widget = view.asWidget(
            children,
            backend: backend
        )
        _widget = widget

        let tag = ViewGraphSnapshotter.name(of: NodeView.self)
        if LayoutStats.byTypeEnabled {
            LayoutStats.computedByType["W:\(type(of: widget as AnyObject))", default: 0] += 1
            LayoutStats.computedByType["N:\(tag)", default: 0] += 1
        }
        backend.tag(widget: widget, as: tag)

        // Update the view and its children when state changes (children are always updated first).
        forEachField(of: view) { name, _, fieldValue in
            #if DEBUG
                if name == "state", fieldValue is ObservableObject {
                    logger.warning(
                        """
                        the View.state protocol requirement has been removed in favour of \
                        SwiftUI-style @State annotations; decorate \(NodeView.self).state \
                        with the @State property wrapper to restore previous behaviour
                        """
                    )
                }
            #endif

            guard let value = fieldValue as? any ObservableProperty else {
                return // i.e. continue
            }

            // Fork: each state queues its own update, so a handler that sets several of a
            // view's states laid the view out once per state. The first update evaluates the
            // body with all of them; the rest find nothing left to show and are dropped. The
            // node is dirty from the change on, so a layout that runs for another reason before
            // the queued update passes the new body's views down too.
            cancellables.append(value.didChange.observe { [weak self] in
                self?.stateChanges &+= 1
                self?.inputsDirty = true
            })
            let cancellable = value.didChange.observeAsUIUpdater(backend: backend) { [weak self] in
                guard let self, self.stateChanges != self.stateChangesLaidOut else { return }
                LayoutStats.recordInvalidation(NodeView.self, cause: "state \(name)")
                self.inputsDirty = true
                self.bottomUpUpdate()
            }
            cancellables.append(cancellable)
        }
    }

    deinit {
        LayoutStats.liveNodes -= 1
        retireTrackings()
    }

    /// Fork: every tracking this node installed and that hasn't fired yet. Native Observation
    /// removes a tracking's registrations only when a property it read changes, so a tracking
    /// whose properties never change stayed registered with every object it read for that
    /// object's whole life: each body evaluation of each node left one behind (about 0.8 KB),
    /// and navigating the board grew the app by megabytes a minute. Changing this object fires
    /// them, and a fired tracking removes all its registrations; their handlers see a retired
    /// observation and do nothing.
    /// (Linux only: Apple platforms older than the Observation module have no registrar for it.)
    #if os(Linux)
        private let trackingLifetime = TrackingLifetime()
    #endif

    /// Ends this node's trackings so far: before a new observation (a layout evaluating the
    /// body again) and when the node goes away.
    nonisolated private func retireTrackings() {
        #if os(Linux)
            trackingLifetime.generation &+= 1
        #endif
    }

    func trackBody<Result>(_ computation: () -> Result) -> Result {
        if LayoutStats.byTypeEnabled {
            LayoutStats.trackedByType[String(String(describing: NodeView.self).prefix(80)), default: 0] += 1
        }
        let observationID = currentViewModelObservationID
        // Run the body without the caller's scope, then observe only it.
        let previous = BodyTracking.current
        BodyTracking.current = nil
        defer { BodyTracking.current = previous }
        #if os(Linux)
            let lifetime = trackingLifetime
        #endif
        return ObservationPolyfillCore.withObservationTracking {
            // Fork: part of every tracking of this node, so bumping it ends them (see
            // `retireTrackings`).
            #if os(Linux)
                _ = lifetime.generation
            #endif
            return computation()
        } onChange: { [backend, weak self] in
            // Fork: like a state change (see `init`), an observed change dirties the node now,
            // not when the queued update runs. A layout that runs first for another reason (a
            // child's resize) evaluates the body with the new values, and its children must see
            // a new output version to take the views it passes down.
            if Thread.isMainThread {
                let current = MainActor.assumeIsolated { () -> Bool in
                    guard let self, self.currentViewModelObservationID == observationID else { return false }
                    self.inputsDirty = true
                    return true
                }
                // A retired tracking (a node laid out again since, or gone) has nothing to update.
                guard current else { return }
            }
            backend.runInMainThread {
                guard let self, self.currentViewModelObservationID == observationID else { return }
                self.viewModelDidChange(backend: backend)
            }
        }
    }

    func viewModelDidChange<B: BackendFeatures.Core>(backend: B) {
        LayoutStats.recordInvalidation(NodeView.self, cause: "observed")
        inputsDirty = true
        bottomUpUpdate()
    }

    /// Triggers the view to be updated as part of a bottom-up chain of updates (where either the
    /// current view gets updated due to a state change and has potential to trigger its parent to
    /// update as well, or the current view's child has propagated such an update upwards).
    private func bottomUpUpdate() {
        // Fork: a view a custom layout sees through only records its children (see
        // ``FlatLayoutSession``); the layout lays them out again, collecting them anew.
        if let flatLayoutSession = parentEnvironment.flatLayoutSession {
            flatLayoutSession.rootOnResize(currentLayout?.size ?? .zero)
            return
        }
        // First we compute what size the view will be after the update. If it will change size,
        // propagate the update to this node's parent instead of updating straight away.
        let currentSize = currentLayout?.size
        let newLayout = self.computeLayout(
            proposedSize: lastProposedSize,
            environment: parentEnvironment
        )

        self.currentLayout = newLayout
        if newLayout.size != currentSize {
            resultCache[lastProposedSize] = newLayout
            parentEnvironment.onResize(newLayout.size)
        } else {
            // Fork: the size is the same only at the proposal the parent's commit pinned (a
            // scroll view under a frame with a maximum height keeps the height the frame gave
            // it as its content grows). At the parent's own proposal it may have changed, and
            // then the parent lays this node out again.
            if let parentProposal, parentProposal != lastProposedSize, let parentProposalSize {
                let environment = parentEnvironment
                let probe = computeLayout(
                    proposedSize: parentProposal,
                    environment: environment.with(\.allowLayoutCaching, true)
                )
                parentEnvironment = environment
                if probe.size != parentProposalSize {
                    environment.onResize(probe.size)
                    return
                }
            }
            // Same size at the current proposal, but sizes at other proposals
            // may have changed: drop the ancestors' cached probe results.
            parentEnvironment.onResize(LayoutContext.invalidationSignal)
            if let relayOutSheet = parentEnvironment.relayOutSheet {
                relayOutSheet()
            } else {
                _ = self.commit()
            }
        }
    }

    /// Fork: drops cached layouts for proposals other than the current one,
    /// here and in every ancestor.
    private func invalidateProbeResults() {
        // Nothing but the current result cached: every cached result above
        // that went through this node used its current (unchanged) size, so
        // the walk can stop here.
        if resultCache.count == 0 || (resultCache.count == 1 && resultCache[lastProposedSize] != nil) {
            return
        }
        let current = resultCache[lastProposedSize]
        let currentIsFinal = finalResultProposals.contains(lastProposedSize)
        resultCache.removeAll(keepingCapacity: true)
        finalResultProposals.removeAll(keepingCapacity: true)
        if let current { resultCache[lastProposedSize] = current }
        if currentIsFinal { finalResultProposals.insert(lastProposedSize) }
        parentEnvironment.onResize(LayoutContext.invalidationSignal)
    }

    private func updateEnvironment(_ environment: EnvironmentValues) -> EnvironmentValues {
        // Fork: one closure (an environment copy each) for both the resize
        // chain and probe-cache invalidation (`LayoutContext.invalidationSignal`).
        environment.with(\.onResize) { [weak self] size in
            guard let self else { return }
            if size.width.isNaN {
                self.invalidateProbeResults()
                return
            }
            self.layoutDirty = true
            self.bottomUpUpdate()
        }
    }

    /// Recomputes the view's body and computes its layout and the layout of
    /// its children.
    ///
    /// The view may or may not propagate the update to its children depending
    /// on the nature of the update. If `newView` is provided (in the case that
    /// the parent's body got updated) then it simply replaces the old view
    /// while inheriting the old view's state.
    ///
    /// - Parameters:
    ///   - newView: The recomputed view.
    ///   - proposedSize: The view's proposed size.
    ///   - environment: The current environment.
    /// - Returns: The result of laying out the view.
    public func computeLayout(
        with newView: NodeView? = nil,
        proposedSize: ProposedViewSize,
        environment: EnvironmentValues
    ) -> ViewLayoutResult {
        // Defensively ensure that all future scene implementations obey this
        // precondition. By putting the check here instead of only in views
        // that require `environment.window` (such as the alert modifier view),
        // we decrease the likelihood of a bug like this flying under the radar.
        precondition(
            environment.window != nil,
            "View graph updated without parent window present in environment"
        )

        // Fork: a custom layout collecting its subviews (see ``FlatLayoutSession``). A view it
        // sees through records its children below; any other view is one subview, which the
        // layout measures and places itself, with the environment it would have had here.
        let flatLayoutSession = environment.flatLayoutSession
        if let flatLayoutSession, !(NodeView.self is any FlatLayoutTransparent.Type) {
            let version = LayoutContext.parentVersion
            var leafEnvironment = environment
            leafEnvironment.flatLayoutSession = nil
            // The layout owns where the subview goes, so the subview's resizes lay it out again.
            leafEnvironment.onResize = flatLayoutSession.rootOnResize
            flatLayoutSession.registerLeaf(
                LayoutSystem.LayoutableChild(
                    computeLayout: { [self] proposedSize, environment in
                        let enclosingVersion = LayoutContext.parentVersion
                        LayoutContext.parentVersion = version
                        defer { LayoutContext.parentVersion = enclosingVersion }
                        return computeLayout(
                            with: newView,
                            proposedSize: proposedSize,
                            environment: leafEnvironment.with(\.allowLayoutCaching, environment.allowLayoutCaching)
                        )
                    },
                    commit: { [self] in commit() },
                    tag: "\(NodeView.self)"
                )
            )
            return .leafView(size: .zero)
        }

        if !hasHadFirstUpdate {
            // We show the widget here instead of in init, because in init the widget
            // hasn't been added to its parent widget yet.
            backend.show(widget: widget)
            hasHadFirstUpdate = true
        }

        // Fork: reuse layouts while nothing this node depends on changed. A
        // view passed in by a parent whose own inputs were unchanged is the
        // same view (bodies are functions of their inputs), so it doesn't
        // dirty this node; a window-wide change (``DataGeneration``) does.
        let parentVersion = LayoutContext.parentVersion
        if let newView, parentVersion != seenParentVersion {
            if let boundary = newView as? any EquatableBoundary,
                environment.hasSameValues(as: parentEnvironment), boundary.canReuse(previous: view)
            {
                // Fork: an equal view in an equivalent environment shows what it showed.
                seenParentVersion = parentVersion
            } else {
                inputsDirty = true
            }
        }
        if epoch != DataGeneration.current { inputsDirty = true }
        // Fork: a view seen through records its children for the session at hand, so a cached
        // result (an earlier session's) is never one to reuse.
        if inputsDirty || layoutDirty || flatLayoutSession != nil {
            resultCache.removeAll(keepingCapacity: true)
            finalResultProposals.removeAll(keepingCapacity: true)
        } else if !environment.allowLayoutCaching {
            if proposedSize == lastProposedSize, currentLayoutIsFinal, let currentLayout {
                LayoutStats.cacheHits += 1
                // The subtree is already committed with this layout: skip it.
                reusedFinalLayout = committedCurrentLayout
                return currentLayout
            }
            // Fork: a frame's commit lays its child out again at the size it pinned (a column
            // given its content's height, then each card its share), so a clean node alternates
            // between two final proposals and never matched the last one: a parent's body
            // running again laid every clean row of a list out twice. A clean node's result
            // at a proposal still holds; only its descendants' current layouts may belong to
            // another proposal, so unless the subtree is committed at this one, the commit lays
            // it out for real first.
            if finalResultProposals.contains(proposedSize), let cachedResult = resultCache[proposedSize],
                !laidOutSinceCommit, let committedProposal
            {
                LayoutStats.cacheHits += 1
                currentLayout = cachedResult
                currentLayoutIsFinal = true
                lastProposedSize = proposedSize
                lastFinalProposal = proposedSize
                lastFinalEnvironment = environment
                if newView != nil, !LayoutContext.isPinnedRelayout {
                    parentProposal = proposedSize
                    parentProposalSize = cachedResult.size
                }
                let isCommitted = proposedSize == committedProposal
                committedCurrentLayout = isCommitted
                reusedFinalLayout = isCommitted
                needsLayoutBeforeCommit = !isCommitted
                return cachedResult
            }
        } else if let cachedResult = resultCache[proposedSize] {
            LayoutStats.cacheHits += 1
            return cachedResult
        }
        reusedFinalLayout = false
        needsLayoutBeforeCommit = false
        laidOutSinceCommit = true
        if inputsDirty || outputVersion == 0 { outputVersion = ObservationIDs.next() }
        // Only a layout that receives a view consumes the parent's output version.
        // A bottom-up layout has no new view and runs outside its parent's layout.
        // Keep its version so the parent can reuse the result just computed.
        if newView != nil { seenParentVersion = parentVersion }

        LayoutStats.computed += 1
        if LayoutStats.byTypeEnabled {
            LayoutStats.computedByType[String(String(describing: NodeView.self).prefix(40)), default: 0] += 1
            if NodeView.self == LayoutStats.traceType {
                LayoutStats.computedByType["P[\(proposedSize.width.map { "\($0)" } ?? "nil")x\(proposedSize.height.map { "\($0)" } ?? "nil")|cache=\(environment.allowLayoutCaching)]", default: 0] += 1
            }
        }

        parentEnvironment = environment
        lastProposedSize = proposedSize

        // Fork: the bodies below record the states they read (see ``StateReadBoundary``).
        let enclosingRecorder = StateReads.current
        StateReads.current = environment.stateReadRecorder
        defer { StateReads.current = enclosingRecorder }

        let previousView: NodeView?
        if let newView {
            previousView = view
            view = newView
        } else {
            previousView = nil
        }

        let viewEnvironment = updateEnvironment(environment)

        dynamicPropertyUpdater.update(view, with: viewEnvironment, previousValue: previousView)
        stateChangesLaidOut = stateChanges

        // Fork change: only reads made while evaluating this node's body are
        // observed (see BodyTracking); a new ID retires earlier observations.
        currentViewModelObservationID = ObservationIDs.next()
        retireTrackings()
        LayoutContext.parentVersion = outputVersion
        let result = BodyTracking.withCurrent(self) {
            view.computeLayout(
                widget,
                children: children,
                proposedSize: proposedSize,
                environment: viewEnvironment,
                backend: backend
            )
        }
        LayoutContext.parentVersion = parentVersion

        // We assume that the view's sizing behaviour won't change between consecutive
        // layout computations and the following commit, because groups of updates
        // following that pattern are assumed to be occurring within a single overarching
        // view update. Under that assumption, we can cache view layout results.
        if flatLayoutSession == nil {
            resultCache[proposedSize] = result
            if environment.allowLayoutCaching {
                finalResultProposals.remove(proposedSize)
            } else {
                finalResultProposals.insert(proposedSize)
            }
        }

        currentLayout = result
        currentLayoutIsFinal = !environment.allowLayoutCaching
        if currentLayoutIsFinal {
            lastFinalProposal = proposedSize
            lastFinalEnvironment = environment
            if newView != nil, !LayoutContext.isPinnedRelayout {
                parentProposal = proposedSize
                parentProposalSize = result.size
            }
        }
        committedCurrentLayout = false
        inputsDirty = false
        layoutDirty = false
        epoch = DataGeneration.current
        return result
    }

    /// Commits the view's most recently computed layout and any view state changes
    /// that have occurred since the last update (e.g. text content changes or font
    /// size changes).
    ///
    /// - Returns: The most recently computed layout. Guaranteed to match the
    ///   result of the last call to ``computeLayout(with:proposedSize:environment:)``.
    public func commit() -> ViewLayoutResult {
        // Fork: a caching probe ran after this node's last real layout (a parent reused its own
        // final layout without laying this node out again), so `currentLayout` is the probe's;
        // committing it would size the widgets for the probe's proposal (often zero).
        if !currentLayoutIsFinal, let proposal = lastFinalProposal, let environment = lastFinalEnvironment {
            _ = computeLayout(proposedSize: proposal, environment: environment)
        } else if needsLayoutBeforeCommit, let proposal = lastFinalProposal, let environment = lastFinalEnvironment {
            // Fork: `currentLayout` is a cached result at a proposal the subtree isn't committed at.
            layoutDirty = true
            _ = computeLayout(proposedSize: proposal, environment: environment)
        }
        guard let currentLayout else {
            logger.warning("layout committed before being computed, ignoring")
            return .leafView(size: .zero)
        }

        if reusedFinalLayout {
            reusedFinalLayout = false
            return currentLayout
        }
        LayoutStats.commits += 1
        committedProposal = lastProposedSize
        laidOutSinceCommit = false

        if !currentLayout.isNeverFocusable {
            BackendHelpers.applyFocusRelatedProperties(
                from: parentEnvironment,
                to: AnyWidget(widget),
                with: backend
            )
        }

        if parentEnvironment.allowLayoutCaching {
            logger.warning(
                "committing layout computed with caching enabled; results may be invalid",
                metadata: ["NodeView": "\(NodeView.self)"]
            )
        }
        if currentLayout.size.height == .infinity || currentLayout.size.width == .infinity {
            logger.warning(
                "infinite height or width on commit",
                metadata: [
                    "NodeView": "\(NodeView.self)",
                    "currentLayout.size": "\(currentLayout.size)",
                    "lastProposedSize": "\(lastProposedSize)",
                ]
            )
        }

        // Fork: commit with the environment computeLayout gives the view, whose onResize reaches
        // this node. A stack that lays its children out again on commit (an HStack offered no
        // height) otherwise hands them the parent's onResize, so a child that later shrinks skips
        // this node, and the parent reuses this node's stale layout.
        // Some layouts redistribute at commit. They still hand children the
        // same inputs as computeLayout, so use the same parent version.
        let enclosingVersion = LayoutContext.parentVersion
        LayoutContext.parentVersion = outputVersion
        defer { LayoutContext.parentVersion = enclosingVersion }
        view.commit(
            widget,
            children: children,
            layout: currentLayout,
            environment: updateEnvironment(parentEnvironment),
            backend: backend
        )
        // Fork: cached results stay valid while the node is clean (they're
        // dropped when it gets dirty), so they survive the commit.
        committedCurrentLayout = currentLayoutIsFinal

        backend.showUpdate(of: widget)

        return currentLayout
    }
}

#if os(Linux)
/// Fork: an observable value each view graph node reads in every tracking it installs, so the
/// node can end them (see `ViewGraphNode.trackingLifetime`). Written by hand rather than with
/// the macro, so it uses the platform's own registrar, as the trackings do.
final class TrackingLifetime: Observation.Observable, @unchecked Sendable {
    private let registrar = Observation.ObservationRegistrar()
    private var storedGeneration: UInt64 = 0

    var generation: UInt64 {
        get {
            registrar.access(self, keyPath: \.generation)
            return storedGeneration
        }
        set {
            registrar.withMutation(of: self, keyPath: \.generation) { storedGeneration = newValue }
        }
    }
}
#endif
