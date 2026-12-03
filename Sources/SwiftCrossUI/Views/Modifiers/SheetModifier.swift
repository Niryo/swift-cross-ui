extension View {
    /// Presents a conditional modal overlay. `onDismiss` gets invoked when the
    /// sheet is dismissed.
    ///
    /// On most platforms sheets appear as form-style modals. On tvOS, sheets
    /// appear as full screen overlays (non-opaque).
    ///
    /// `onDismiss` isn't called when the sheet gets dismissed programmatically
    /// (i.e. by setting `isPresented` to `false`).
    ///
    /// `onDismiss` gets called *after* the sheet has been dismissed by the
    /// underlying UI framework, and *before* `isPresented` gets set to false.
    ///
    /// - Parameters:
    ///   - isPresented: A binding controlling whether the sheet is presented.
    ///   - onDismiss: An action to perform when the sheet is dismissed
    ///     by the user.
    ///   - content: The content of the sheet
    public func sheet<SheetContent: View>(
        isPresented: Binding<Bool>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> SheetContent
    ) -> some View {
        SheetModifier(
            isPresented: isPresented,
            body: TupleView1(self),
            onDismiss: onDismiss,
            sheetContent: content
        )
    }
}

struct SheetModifier<Content: View, SheetContent: View>: TypeSafeView {
    typealias Children = SheetModifierViewChildren<Content, SheetContent>

    var isPresented: Binding<Bool>
    var body: TupleView1<Content>
    var onDismiss: (() -> Void)?
    var sheetContent: () -> SheetContent

    var sheet: Any?

    func children<Backend: BaseAppBackend>(
        backend: Backend,
        snapshots: [ViewGraphSnapshotter.NodeSnapshot]?,
        environment: EnvironmentValues
    ) -> Children {
        let bodyViewGraphNode = ViewGraphNode(
            for: body.view0,
            backend: backend,
            environment: environment
        )
        let bodyNode = AnyViewGraphNode(bodyViewGraphNode)

        return SheetModifierViewChildren(
            childNode: bodyNode,
            sheetContentNode: nil,
            sheet: nil
        )
    }

    func asWidget<Backend: BaseAppBackend>(
        _ children: Children,
        backend: Backend
    ) -> Backend.Widget {
        children.childNode.widget.into()
    }

    func computeLayout<Backend: BaseAppBackend>(
        _ widget: Backend.Widget,
        children: Children,
        proposedSize: ProposedViewSize,
        environment: EnvironmentValues,
        backend: Backend
    ) -> ViewLayoutResult {
        children.childNode.computeLayout(
            with: body.view0,
            proposedSize: proposedSize,
            environment: environment
        )
    }

    @CastBackend<BackendFeatures.Sheets>(backendGenericName: "NewBackend")
    func commit<Backend: BaseAppBackend>(
        _: Backend.Widget,
        children: Children,
        layout: ViewLayoutResult,
        environment: EnvironmentValues,
        backend: Backend
    ) {
        _ = children.childNode.commit()

        if isPresented.wrappedValue {
            let needsPresenting = children.sheet == nil

            let sheet: NewBackend.Sheet
            if children.sheetContentNode == nil {
                let sheetViewGraphNode = ViewGraphNode(
                    for: sheetContent(),
                    backend: backend,
                    environment: environment
                )
                let sheetContentNode = AnyViewGraphNode(sheetViewGraphNode)
                children.sheetContentNode = sheetContentNode

                sheet = backend.createSheet(
                    content: children.sheetContentNode!.widget.into()
                )
            } else {
                guard
                    let existingSheet = children.sheet,
                    let castedSheet = existingSheet as? NewBackend.Sheet
                else {
                    logger.warning(
                        """
                        SheetModifier has a nil sheet, even though the sheet \
                        has already been presented
                        """
                    )
                    return
                }
                sheet = castedSheet
            }

            let dismissAction = DismissAction(action: { [isPresented] in
                isPresented.wrappedValue = false
            })

            // Fork: an update inside the sheet's content (its own state changed, say) lays out
            // and commits the sheet again from its root. Sent to the presenting view's
            // ancestors, as the outer environment would send a size change, it re-lays out the
            // window, which reuses its unchanged layout and never reaches the sheet, so the
            // content never commits.
            let relayOut: @MainActor () -> Void = { [weak children] in children?.relayOutSheet?() }
            var sheetEnvironment =
                environment
                    .with(\.dismiss, dismissAction)
                    .with(\.sheet, sheet)
                    .with(\.relayOutSheet, relayOut)
            sheetEnvironment = sheetEnvironment.with(\.onResize) { size in
                guard !size.width.isNaN else { return }
                relayOut()
            }

            let window = environment.window!
            func layOutAndUpdate(_ children: Children, with content: SheetContent, fromRoot: Bool) {
                guard let contentNode = children.sheetContentNode else { return }
                // From the root, the content is laid out as if its parent had changed, so
                // every node inside the sheet lays out and commits again.
                let parentVersion = LayoutContext.parentVersion
                if fromRoot { LayoutContext.parentVersion = ObservationIDs.next() }
                _ = contentNode.computeLayout(
                    with: content,
                    proposedSize: .unspecified,
                    environment: sheetEnvironment
                )
                LayoutContext.parentVersion = parentVersion
                let result = contentNode.commit()
                let preferences = result.preferences
                backend.updateSheet(
                    sheet,
                    window: window as! NewBackend.Window,
                    // We intentionally use the outer environment rather than
                    // sheetEnvironment here, because this is meant to be the sheet's
                    // environment, not that of its content.
                    environment: environment,
                    size: result.size.vector,
                    // Fork: weak, so the presenting view's nodes can go while the sheet shows
                    // (see `SheetModifierViewChildren.dismissOnRelease`).
                    onDismiss: { [weak children] in if let children { handleDismiss(children: children) } },
                    cornerRadius: preferences.presentationCornerRadius,
                    detents: preferences.presentationDetents ?? [],
                    dragIndicatorVisibility: preferences.presentationDragIndicatorVisibility
                        ?? .automatic,
                    backgroundColor: preferences.presentationBackground?.resolve(in: environment),
                    interactiveDismissDisabled: preferences.interactiveDismissDisabled ?? false
                )
            }
            layOutAndUpdate(children, with: sheetContent(), fromRoot: false)
            children.relayOutSheet = { [weak children] in
                if let children { layOutAndUpdate(children, with: sheetContent(), fromRoot: true) }
            }

            let parentSheet = environment.sheet.map { $0 as! NewBackend.Sheet }

            if needsPresenting {
                backend.presentSheet(
                    sheet,
                    window: window as! NewBackend.Window,
                    parentSheet: parentSheet
                )
            }

            children.sheet = sheet
            children.window = window
            children.parentSheet = parentSheet
            children.dismissOnRelease = {
                backend.dismissSheet(sheet, window: window as! NewBackend.Window, parentSheet: parentSheet)
            }
        } else if !isPresented.wrappedValue && children.sheet != nil {
            backend.dismissSheet(
                children.sheet as! NewBackend.Sheet,
                window: children.window! as! NewBackend.Window,
                parentSheet: children.parentSheet.map { $0 as! NewBackend.Sheet }
            )
            children.sheet = nil
            children.window = nil
            children.parentSheet = nil
            children.sheetContentNode = nil
            children.relayOutSheet = nil
            children.dismissOnRelease = nil
        }
    }

    func handleDismiss(children: Children) {
        onDismiss?()
        children.sheet = nil
        children.window = nil
        children.parentSheet = nil
        children.sheetContentNode = nil
        children.relayOutSheet = nil
        children.dismissOnRelease = nil
        isPresented.wrappedValue = false
    }
}

class SheetModifierViewChildren<Child: View, SheetContent: View>: ViewGraphNodeChildren {
    var widgets: [AnyWidget] {
        [childNode.widget]
    }

    var erasedNodes: [ErasedViewGraphNode] {
        var nodes: [ErasedViewGraphNode] = [ErasedViewGraphNode(wrapping: childNode)]
        if let sheetContentNode {
            nodes.append(ErasedViewGraphNode(wrapping: sheetContentNode))
        }
        return nodes
    }

    var childNode: AnyViewGraphNode<Child>
    var sheetContentNode: AnyViewGraphNode<SheetContent>?
    var sheet: Any?
    var window: Any?
    var parentSheet: Any?
    /// Lays out and commits the presented sheet again after its content resized.
    var relayOutSheet: (@MainActor () -> Void)?
    /// Fork: dismisses the presented sheet. A view that leaves the window while its sheet shows
    /// (an alert whose action closed the page that presented it) takes the sheet with it, as
    /// SwiftUI does; otherwise the sheet stays up with nothing left to dismiss it.
    var dismissOnRelease: (@MainActor () -> Void)?

    deinit {
        guard let dismissOnRelease else { return }
        MainActor.assumeIsolated { dismissOnRelease() }
    }

    init(
        childNode: AnyViewGraphNode<Child>,
        sheetContentNode: AnyViewGraphNode<SheetContent>?,
        sheet: Any?
    ) {
        self.childNode = childNode
        self.sheetContentNode = sheetContentNode
        self.sheet = sheet
    }
}
