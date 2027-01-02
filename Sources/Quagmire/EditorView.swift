import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif


/// Single-page block editor.
///
/// **One EditorView per document.** Each `(document, state)` pair is one editing
/// session. Don't reuse the same EditorView with a different `Document` or
/// `EditorState` — the editor caches focus, undo, and gesture state internally
/// and assumes both are stable. To switch documents, create a fresh
/// `EditorView` with a fresh `EditorState` (typically by giving each navigation
/// destination its own wrapper view that owns the state).
public struct EditorView: View {
    public let document: Document
    /// Editor session state — selection, edit mode, gestures, hover, expanded
    /// toggles, drop targets. Owned by the host (typically `@State` in a parent
    /// view) so sibling UI can observe what the user is doing. Mutation flows
    /// through named methods inside the package; the host can read but not write.
    public var state: EditorState
    /// Host integration — file I/O, navigation, paste/copy serialization, etc.
    /// Held by reference (the protocol is class-bound) so this `EditorView`
    /// struct's identity stays stable across host re-renders, which is what
    /// lets `.equatable()` gating actually work for the row wrapper. See
    /// `EditorHost`.
    public let host: any EditorHost
    public let configuration: EditorConfiguration
    public let pinchDictation: EditorPinchDictation?
    public let topOverscrollAction: EditorTopOverscrollAction?
    /// Present the document with the ordinary rich block renderer while
    /// suppressing every authored mutation and edit-mode focus transition.
    /// Scrolling, links, finding, and local section expansion remain available.
    public let readOnly: Bool
    public let pageFooter: AnyView?
    var editorAccessories: [EditorAccessory] = []
    var accessoryReveal: EditorAccessoryReveal?
    var unavailableAccessories: ([String]) -> Void = { _ in }
    var editorBulletMarkers: [EditorBulletMarker] = []
    var editorPeers: [EditorPeer] = []
    var editorCallouts: [EditorCallout] = []
    var codeHighlight: @MainActor (String, String?) -> AttributedString? = { _, _ in nil }
    var codeDrawing: @MainActor (Block) -> AnyView? = { _ in nil }
    var codeControl: @MainActor (Block) -> AnyView? = { _ in nil }
    var tintsPeerRows = false
    var belowTitle: AnyView?

    // View-shaped @State that doesn't move into EditorState because it's tied to
    // SwiftUI/UIKit lifecycle (FocusState must live on a View; row-frame cache
    // is a layout output; gesture-internal flags are bookkeeping for UIKit
    // bridges; Environment must be read inside View.body).

    /// Drives the active editor's `.focused()` on iOS (UITextView). On macOS this is
    /// written but never read as a focus source — the NSTextView grabs first responder
    /// directly via `MacBlockTextViewRegistry.makeFirstResponder`. Both writes are
    /// driven from `.onChange(of: state.sessionState)` rather than scattered call sites.
    @FocusState var editorFocused: BlockID?
    /// Drives the page container's focusability for nav-mode key handling. Written only
    /// from `.onChange(of: state.sessionState)` (and once on first appear).
    @FocusState var pageFocused: Bool
    /// Bumped by `forcePageFocusGrab()` to request a re-grab of page focus.
    /// A `.onChange(of: pageFocusToken)` in body runs the false→true flip on
    /// the next runloop tick. Using a token (rather than writing `pageFocused`
    /// directly from each call site) means a same-value re-grab — needed when
    /// `pageFocused` is already `true` but SwiftUI dropped first-responder
    /// during a layout reset — fires reliably on every bump.
    @State var pageFocusToken: Int = 0
    /// The live text view's selection channel: host requests reach it, and it
    /// reports the caret back into `state.textSelection`.
    @State var liveTextSelection = LiveTextSelection()
    #if os(macOS)
    /// Single-slot weak handle to the currently-mounted NSTextView. Only one editor
    /// mounts at a time (gated by `isEditing`), so `transferFocus(to: .editor(id))`
    /// can ask "is the active editor for this block?" and call `makeFirstResponder`
    /// synchronously instead of waiting for the NSTextView's own async self-grab.
    @State var macActiveTextView = MacActiveTextView()
    /// Intercepts keys that AppKit handles before SwiftUI or NSTextView can apply
    /// the editor's meaning: Tab/Shift-Tab focus traversal and fullscreen Escape.
    @State var macKeyMonitor: Any?
    @State var macContentHasFocus = false
    #endif
    #if os(iOS)
    /// One-tick overlap during inter-block focus transfer: when `state.sessionState` flips
    /// from `.editing(oldID, _)` to `.editing(newID, _)`, we keep `oldID` here for
    /// one runloop. The old row's `BlockTextEditor` stays mounted during that tick,
    /// so when SwiftUI mounts the new row's UITextView and `didMoveToWindow` calls
    /// `becomeFirstResponder`, the old UITextView is still in the window hierarchy.
    /// UIKit transfers first responder synchronously and the soft keyboard stays
    /// up — without this, splitting on Return makes the keyboard hide+show.
    ///
    /// Written by `transferFocus(to:)` synchronously, BEFORE the `state.sessionState`
    /// mutation, so the first body re-render that sees the new mode also sees
    /// this transitioning ID — `.onChange(of: state.sessionState)` fires after the
    /// render completes, which would be one tick too late.
    @State var iosTransitioningEditorID: BlockID?
    #endif
    /// Document-level undo coordinator. Owns the shared `UndoManager` that NSTextView
    /// typing-undo and structural ops (split/merge/indent/slide/delete/autotransform/
    /// drag-drop) all register against. Recreated implicitly when EditorView's identity
    /// resets; explicitly cleared on document switch via `.onChange(of: document.id)`.
    @State var undoController = DocumentUndoController()
    @State var documentHookToken: UUID?
    @State var editorCommands = EditorCommands()
    /// Canonical source of row geometry: heights per block + prefix-sum
    /// offsets + the LazyVStack's origin in PageHoverCoordinateSpace. All
    /// gesture / hover / cursor-visibility readers consult this. See
    /// `BlockLayoutCache`. Reference type so mutations don't invalidate body.
    @State var layoutCache = BlockLayoutCache()
    /// Hoisted from per-row `@State` so `BlockRow` can stay free of any
    /// DynamicProperty wrapper (which would defeat `.equatable()`). Keyed by
    /// the absolute URL; rows receive only the subset relevant to their text.
    @State var linkPreviews: [URL: LinkPreview] = [:]
    #if os(iOS)
    @State var lastDropHapticTarget: DropTarget?
    @State var lastDropHapticFireAt: Date?
    #endif
    /// A released lift gliding onto its destination after a drop or cancel.
    @State var reorderSettle: ReorderSettle?
    @State var pinchGestureActive = false
    @State var pinchCrossedInsertThreshold = false
    /// Whether an open pinch has been slid into the trailing lock zone
    /// (`armed`), or released there so recording continues hands-free
    /// (`held`). See `PinchLockPhase`.
    @State var pinchLock: PinchLockPhase = .none
    /// Fixed when the gap first opens, from where the fingers were then.
    @State var pinchLockZone: PinchLockZone?
    /// Slide toward arming the lock, 0…1, while it is not yet armed.
    @State var pinchLockProgress: CGFloat = 0
    /// Whether an open pinch has been slid into the leading type zone, so its
    /// release opens the keyboard instead of recording. See `PinchLockZone`.
    @State var pinchTypeArmed = false
    /// Slide toward arming typing, 0…1.
    @State var pinchTypeProgress: CGFloat = 0
    /// Heading / Indent toggles chosen while the pinch is locked.
    @State var pinchInsertStyle: PinchInsertStyle = .contextual
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif
    /// Index of the slot the gap will open at, captured once at gesture start.
    /// Recomputing each update is wrong: as the gap grows it shifts the rows
    /// below it, mutating their `midY`, which can flip the calculation to an
    /// adjacent slot mid-gesture.
    @State var pinchPendingInsertIndex: Int?
    /// The recorder begins asynchronously when a small pinch crosses its
    /// insertion threshold. Holding the task lets release await a start that
    /// may still be activating the audio session.
    @State var pinchDictationBeginTask: Task<Bool, Never>?
    /// While transcription is finishing, further pinch inserts are gated so
    /// one shared host recorder cannot be asked to serve two inline drafts.
    @State var pinchDictationCompletionTask: Task<Void, Never>?
    /// The latest recorder cancellation, which a restarted recording awaits.
    @State var pinchDictationCancelTask: Task<Void, Never>?
    /// A host's volatile speech results render through the ordinary block row
    /// without entering the authored document. This gives the preview the
    /// eventual row's exact typography and wrapping while keeping partial
    /// recognition out of persistence and undo.
    @State var pinchDictationDraft: PinchDictationDraft?
    /// The block a typing pinch just inserted, while its caret lands.
    @State var pinchLandingCaretBlock: BlockID?
    @State var scrollMetrics = PageScrollMetrics()
    @State var scrollPosition = ScrollPosition()
    @State var findPresented = false
    @State var findQuery = ""
    @State var findSelectionIndex = 0
    @State var findFocusRequest = 0
    @State var filterCommandPresented = false
    @State var filterCommandText = ""
    @State var filterCommandFocusRequest = 0
    /// The open block menu, anchored on one row. The rows it acts on are the
    /// nav-mode selection, as on the Mac; on iOS a swipe on another row
    /// while the menu is up adds it to that selection or takes it out.
    struct BlockActionSheet: Identifiable {
        private(set) var anchorID: BlockID

        var id: BlockID { anchorID }

        init(id: BlockID) {
            anchorID = id
        }

        /// The menu after the selection changed under it: it stays on its
        /// row while that row is selected, moves to the first selected row
        /// otherwise, and closes once nothing is selected.
        @MainActor
        func following(_ selection: Set<BlockID>, in document: Document) -> BlockActionSheet? {
            if selection.contains(anchorID) { return self }
            let first = selection.min { lhs, rhs in
                (document.documentOrder(of: lhs) ?? .max) < (document.documentOrder(of: rhs) ?? .max)
            }
            return first.map(BlockActionSheet.init(id:))
        }
    }
    @State var actionSheet: BlockActionSheet?
    /// DocumentLink row whose marker anchors the page-icon picker.
    @State var iconPickerBlockID: BlockID?
    /// The bullet whose marker popover is open.
    @State var bulletMarkerPopoverBlockID: BlockID?

    /// Owns the in-flight `@`-mention query so a newer keystroke cancels the
    /// previous one. See `MentionSearch`.
    @State var mentionSearch = MentionSearch()
    /// One host action may run at a time. The task is retained so leaving the
    /// editor cancels its lifetime before an async result can touch the page.
    @State var runningBlockActionID: String?
    @State var runningBlockActionTitle: String?
    @State var blockActionTask: Task<Void, Never>?
    @State var blockActionErrorTitle: String?
    @State var blockActionErrorMessage: String?

    public init(
        document: Document,
        state: EditorState,
        host: any EditorHost,
        configuration: EditorConfiguration = EditorConfiguration(),
        pinchDictation: EditorPinchDictation? = nil,
        topOverscrollAction: EditorTopOverscrollAction? = nil,
        readOnly: Bool = false
    ) {
        self.document = document
        self.state = state
        self.host = host
        self.configuration = configuration
        self.pinchDictation = pinchDictation
        self.topOverscrollAction = topOverscrollAction
        self.readOnly = readOnly
        self.pageFooter = nil
    }

    public init<Footer: View>(
        document: Document,
        state: EditorState,
        host: any EditorHost,
        configuration: EditorConfiguration = EditorConfiguration(),
        pinchDictation: EditorPinchDictation? = nil,
        topOverscrollAction: EditorTopOverscrollAction? = nil,
        readOnly: Bool = false,
        @ViewBuilder pageFooter: () -> Footer
    ) {
        self.document = document
        self.state = state
        self.host = host
        self.configuration = configuration
        self.pinchDictation = pinchDictation
        self.topOverscrollAction = topOverscrollAction
        self.readOnly = readOnly
        self.pageFooter = AnyView(pageFooter())
    }

    public var body: some View {
        GeometryReader { geometry in
            let snapshot = document.displayedChildren
            let numbering = NumberingContext.compute(snapshot)
            // Tree-aware visible-row layout walk — yields one VisibleRow per
            // displayed block, each carrying its slot, depth, and prev-sibling
            // reference so the ForEach below can iterate over the rows array
            // directly (no `Array(...enumerated())` allocation per body eval —
            // a fresh enumerated wrapper would defeat LazyVStack's identity
            // diff and force the whole visible list through `placeSubviews`
            // on every transaction).
            let unprojectedRows = rowsBeforeReorderSourceRemoval(snapshot: snapshot)
            let visibleRows = projectedRowsForActiveReorder(unprojectedRows)
            // Translate the (tree-aware) drop hover and lift footprint into the
            // visible-row slot space the gap renderers operate in. Both gestures
            // render gaps against the body's `ForEach` enumeration index `k`, so
            // anything they need to compare against has to live in slot space.
            let dropHoverSlot = visibleSlotForCurrentDropPath(in: visibleRows)
            let liftFootprint = currentLiftFootprint(in: visibleRows)
            let reorderSourceRow = state.reorderLift.flatMap { lift in
                unprojectedRows.first(where: { $0.id == lift.block.id })
            }
            let trailingSlot = visibleRows.count
            #if os(iOS)
            // iOS shows the nav selection only while the block menu is up.
            let selectedIDs: Set<BlockID> = actionSheet != nil ? state.selection : []
            #else
            let selectedIDs = effectiveSelectedIDs()
            #endif
            let theme = configuration.theme
            let horizontalPadding = theme.pageHorizontalPadding(for: geometry.size.width)
            let visibleRowByID = Dictionary(uniqueKeysWithValues: visibleRows.map { ($0.id, $0) })
            let findMatches = findPresented
                ? pageFindMatches(in: snapshot, query: findQuery)
                : []
            let selectedFindMatch = findMatches.isEmpty
                ? nil
                : findMatches[min(findSelectionIndex, findMatches.count - 1)]
            let findMatchBlockIDs = Set(findMatches.map(\.blockID))
            // A callout sits in the list's rhythm: spaced like a bullet, not a quote.
            let calloutRows = editorCallouts.isEmpty ? Set<BlockID>() : Set(visibleRows.filter { row in
                row.kind == .quote && document.find(row.id).flatMap { callout(for: $0) } != nil
            }.map(\.id))
            let surfaceRows = visibleRows.enumerated().map { index, row in
                let isCallout = calloutRows.contains(row.id)
                let followsCallout = index > 0 && calloutRows.contains(visibleRows[index - 1].id)
                let gap = isCallout && followsCallout ? BlockSpacing.adjacentCalloutGap : BlockSpacing.gap(
                    before: isCallout ? .bullet : row.kind, depth: row.depth,
                    after: followsCallout ? .bullet : row.prevKind, prevDepth: row.prevDepth)
                return RowSurfaceRow(
                    id: row.id,
                    slot: row.slot,
                    depth: row.depth,
                    spacingBefore: gap,
                    pinchGap: pinchExtraGap(forIndex: row.slot),
                    reorderGap: reorderDriftGap(
                        at: row.slot,
                        hoverSlot: dropHoverSlot,
                        liftFootprint: liftFootprint,
                        rows: visibleRows,
                        sourceRow: reorderSourceRow
                    ),
                    isSourceDimmed: reorderSourceOpacity(for: row.id) < 1
                )
            }
            let trailingPinchGap = pinchExtraGap(forIndex: trailingSlot)
            let insertedPinchDraftID = pinchDictationDraft.flatMap { draft in
                document.find(draft.block.id) == nil ? nil : draft.block.id
            }
            let uncommittedPinchDraft = insertedPinchDraftID == nil ? pinchDictationDraft : nil
            let renderedTrailingPinchGap = uncommittedPinchDraft?.slot == trailingSlot
                ? 0
                : trailingPinchGap
            let trailingReorderGap = reorderDriftGap(
                at: trailingSlot,
                hoverSlot: dropHoverSlot,
                liftFootprint: liftFootprint,
                rows: visibleRows,
                sourceRow: reorderSourceRow
            )
            let surfaceActions = RowSurfaceActions<BlockID>(
                onHover: { id in if !readOnly { state.setHoveredBlock(id) } },
                onTapRow: { id, point in
                    #if os(iOS)
                    if actionSheet != nil {
                        toggleActionMenuRow(id)
                        return
                    }
                    #endif
                    guard let row = visibleRowByID[id],
                          let frame = layoutCache.frame(of: id),
                          let block = document.find(id) else { return }
                    #if os(macOS)
                    if NSEvent.modifierFlags.contains(.shift), selectRange(to: id) { return }
                    #endif
                    if readOnly {
                        if case .documentLink = block.kind { _ = navigateIntoDocumentLink(id, at: clickOpenTarget()) }
                        return
                    }
                    if case .documentLink(_, let reference) = block.kind,
                       host.lookupDocument(reference).can(.setIcon),
                       hitsDocumentLinkIconColumn(point: point, rowFrame: frame, depth: row.depth, theme: theme) {
                        openDocumentIconPicker(for: id)
                    } else if isPageTitleBlock(block),
                              point.x - frame.minX <= theme.pageTitleIconColumnWidth {
                        openDocumentIconPicker(for: id)
                    } else if bulletMarker(for: block) != nil,
                              hitsDocumentLinkIconColumn(point: point, rowFrame: frame, depth: row.depth, theme: theme) {
                        // A bullet marker sits in the same marker column.
                        openBulletMarkerPopover(id)
                    } else {
                        handleRowClick(blockID: id)
                    }
                },
                onTapGutter: { id in
                    #if os(iOS)
                    if actionSheet != nil {
                        toggleActionMenuRow(id)
                        return
                    }
                    #endif
                    if let block = document.find(id),
                       block.isHeading || iosGutterTogglesDisclosure(block),
                       isCollapsibleSection(block) {
                        #if os(macOS)
                        handleMacHeadingChevronClick(block, modifiers: NSEvent.modifierFlags)
                        #else
                        toggleSectionExpansion(block)
                        #endif
                    } else if !readOnly {
                        handleHandleClick(blockID: id)
                    }
                },
                onTapBelowRows: { point in
                    #if os(iOS)
                    if actionSheet != nil {
                        actionSheet = nil
                        return
                    }
                    #endif
                    if !readOnly { handleTapBelowRows(at: point) }
                },
                onReorderBegin: { blockID, location, anchor in
                    guard !readOnly else { return }
                    #if os(iOS)
                    selectForIOSReorderStart(on: blockID)
                    #endif
                    state.selectForReorderStart(on: blockID)
                    if anchor == location {
                        preliftReorder(blockID: blockID)
                        Haptics.medium(enabled: configuration.isHapticFeedbackEnabled)
                        Haptics.prepareSelection(enabled: configuration.isHapticFeedbackEnabled)
                    }
                    tickReorderLift(blockID: blockID, at: location, anchorAt: anchor, snapshot: document.displayedChildren)
                    #if os(iOS)
                    // Close only once the lift has taken the menu's rows.
                    if actionSheet != nil { actionSheet = nil }
                    #endif
                },
                shouldBeginIOSReorder: { blockID, location in
                    !readOnly && shouldBeginIOSReorder(on: blockID, at: location)
                },
                onReorderChanged: { location, anchor in
                    guard !readOnly else { return }
                    guard let id = state.reorderLift?.ids.first else { return }
                    tickReorderLift(blockID: id, at: location, anchorAt: anchor, snapshot: document.displayedChildren)
                },
                onReorderEnded: { location in
                    guard !readOnly else { return }
                    endReorderLift(atY: location.y, snapshot: document.displayedChildren)
                },
                onReorderCancelled: {
                    cancelReorderLift()
                },
                onReorderAutoscroll: { location in
                    if !readOnly { applyDropTarget(at: location.y, snapshot: document.displayedChildren) }
                },
                onReorderSettled: { token in
                    finishReorderSettle(token: token)
                },
                onReorderPressHint: { id in
                    // Warm the pickup impact while the hold completes.
                    if id != nil { Haptics.prepareMedium(enabled: configuration.isHapticFeedbackEnabled) }
                },
                onPinchUpdate: { value in
                    !readOnly && handlePinchUpdate(value)
                },
                onPinchCommit: { value in
                    if !readOnly { handlePinchCommit(value) }
                },
                onExternalDropUpdate: { y in
                    if !readOnly { applyDropTarget(at: y, snapshot: document.displayedChildren) }
                },
                onExternalDrop: { string, y in
                    guard !readOnly else { return }
                    if let payload = BlockDragPayload(jsonString: string) {
                        performPayloadDrop(payload, atY: y, snapshot: document.displayedChildren)
                    }
                },
                onExternalDropCancel: {
                    if state.currentDropTarget != nil {
                        state.currentDropTarget = nil
                    }
                    if state.dropSlotHint != nil {
                        state.dropSlotHint = nil
                    }
                    if state.reorderLift == nil { layoutCache.endReorderFrameSnapshot() }
                },
                onReorderHandOff: { event in
                    #if os(macOS)
                    return !readOnly && beginExternalBlockDrag(with: event)
                    #else
                    return false
                    #endif
                },
                onExternalBlockDropUpdate: { y in
                    guard !readOnly else { return }
                    // Hold the rows where they are drawn while the gap opens
                    // under the pointer, as a lift in this window does.
                    if state.reorderLift == nil { layoutCache.beginReorderFrameSnapshot() }
                    applyDropTarget(at: y, snapshot: document.displayedChildren)
                },
                onExternalBlockDrop: { y in
                    !readOnly && performExternalBlockDrop(atY: y)
                }
            )

            RowSurface(
                rows: surfaceRows,
                layoutCache: layoutCache,
                maxContentWidth: theme.maxContentWidth,
                horizontalPadding: horizontalPadding,
                gutterWidth: DragHandle.gutterWidth,
                trailingDropHeight: 32 + renderedTrailingPinchGap + trailingReorderGap,
                activeLift: rowSurfaceLift(in: unprojectedRows),
                settle: rowSurfaceSettle(),
                scrollMetrics: scrollMetrics,
                topOverscrollAction: readOnly ? nil : topOverscrollAction,
                scrollPosition: $scrollPosition,
                isIOSReorderEnabled: !readOnly && !pinchGestureActive,
                isMacReorderEnabled: !readOnly && state.editingBlock == nil,
                isPinchEnabled: !readOnly && state.editingBlock == nil && pinchDictationCompletionTask == nil && pinchLock != .held,
                pinchPreviewSlot: uncommittedPinchDraft?.slot,
                pinchPreviewMinimumHeight: state.pinchPreview?.gapHeight ?? 0,
                pinchPreview: uncommittedPinchDraft.map { draft in
                    AnyView(pinchDictationDraftRow(draft, visibleRows: visibleRows, pageWidth: geometry.size.width))
                },
                footer: pageFooter,
                header: documentAccessories,
                expandedAccessoryRows: Set(editorAccessories.compactMap { accessory in
                    if case let .block(id) = accessory.anchor, accessory.isExpanded.wrappedValue { return id }
                    return nil
                }),
                accessoryLaneWidth: hasPeers || hasCodeControls(in: visibleRows) || editorAccessories.contains { if case .block = $0.anchor { return true }; return false } ? 32 : 0,
                rowMarker: { laneMarkers(at: $0) },
                rowAccessory: { id in
                    guard let content = contentBelow(id) else { return accessoryDetails(at: .block(id)) }
                    return AnyView(VStack(alignment: .leading, spacing: 0) {
                        content.frame(maxWidth: .infinity, alignment: .leading)
                        accessoryDetails(at: .block(id))
                    })
                },
                rowTint: { peerTint(at: $0) },
                rowBubble: { peerBubbles(at: $0) },
                actions: surfaceActions
            ) { id in
                if let row = visibleRowByID[id] {
                    if insertedPinchDraftID == id,
                       let draftBinding = pinchDictationDraftBinding(for: id) {
                        rowView(
                            for: draftBinding,
                            depth: row.depth,
                            numberingIndex: numbering[id],
                            selectedIDs: selectedIDs,
                            isProvisionalText: true
                        )
                    } else {
                        rowView(
                            for: bindingForBlock(id: id),
                            depth: row.depth,
                            numberingIndex: numbering[id],
                            selectedIDs: selectedIDs,
                            landsPinchCaret: pinchLandingCaretBlock == id,
                            isFindMatch: findMatchBlockIDs.contains(id),
                            isCurrentFindMatch: selectedFindMatch?.blockID == id
                        )
                    }
                }
            } liftContent: { id, size, isLanding in
                reorderLiftContent(for: id, size: size, isLanding: isLanding, pageWidth: geometry.size.width)
            }
            // The iOS block menu stays up while the page scrolls, so rows
            // further down can be swiped into its selection.
            .background(theme.background)
            .overlay(alignment: .top) {
                if filterCommandPresented {
                    filterCommandBar()
                        .transition(.move(edge: .top).combined(with: .opacity))
                } else if findPresented {
                    findBar(matches: findMatches)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.16), value: findPresented)
            .animation(.easeOut(duration: 0.16), value: filterCommandPresented)
            .overlay(alignment: .bottom) {
                if let runningBlockActionTitle {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("\(runningBlockActionTitle)…")
                    }
                    .font(theme.body(size: 13))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 18)
                } else if let toast = state.actionToast {
                    HStack(spacing: 12) {
                        Text(toast)
                        Button("Undo") {
                            undoController.undo()
                            state.actionToast = nil
                        }
                    }
                    .font(theme.body(size: 13))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 18)
                }
            }
            #if os(iOS)
            .overlay(alignment: .bottom) {
                if let actionSheet {
                    blockActionMenuContent(for: actionSheet.id)
                        .background(
                            .regularMaterial,
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                        .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
                        .overlay(alignment: .topTrailing) { actionMenuCloseButton() }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 12)
                        .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .bottom)))
                }
            }
            .animation(.easeOut(duration: 0.16), value: actionSheet?.id)
            .overlay {
                if pinchLock != .none {
                    PinchLockOverlay(
                        isHeld: pinchLock == .held,
                        style: pinchInsertStyle,
                        hint: pinchListCommandHint,
                        onToggle: togglePinchInsertStyle,
                        onFinish: { finishLockedPinch() }
                    )
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // Leaving the app ends the recording session; keep what was
                // said rather than dropping it.
                if phase != .active { finishLockedPinch() }
            }
            #endif
            // Hand the controller down through the environment. BlockTextEditor reads it
            // to register typing-burst checkpoints and the final blur flush.
            .environment(\.documentUndoController, undoController)
            .environment(\.editorHost, host)
            .environment(\.editorDocument, document)
            .environment(\.liveTextSelection, liveTextSelection)
            #if os(macOS)
            .environment(\.macActiveTextView, macActiveTextView)
            #endif
            // Publish for App-level CommandGroup so Cmd-Z routes through this EditorView's
            // undo manager regardless of where focus actually lives. Uses scene-level
            // exposure (rather than `.focusedValue`) because in edit mode the NSTextView
            // holds AppKit-level focus, which SwiftUI's per-view focus tracking misses —
            // scene-level remains visible to the menu commands.
            .focusedSceneValue(\.documentUndoController, undoController)
            .focusedSceneValue(\.editorCommands, editorCommands)
            .alert(blockActionErrorTitle ?? "Action Failed", isPresented: Binding(
                get: { blockActionErrorMessage != nil },
                set: {
                    if !$0 {
                        blockActionErrorTitle = nil
                        blockActionErrorMessage = nil
                    }
                }
            )) {
                Button("OK") {
                    blockActionErrorTitle = nil
                    blockActionErrorMessage = nil
                }
            } message: {
                Text(blockActionErrorMessage ?? "")
            }
            #if os(macOS)
            // macOS uses page-level focus for nav-mode hardware keyboard handling.
            // iOS has no such nav mode and no hardware keyboard nav, AND attaching
            // .focusable()/.focused() at the EditorView root registers the editor
            // tree in SwiftUI's focus engine, which then eagerly calls
            // resignFirstResponder on any nested UITextView whenever the view
            // tree updates (insert a row, change state.sessionState). That race hides
            // the soft keyboard mid-split. Skip both on iOS.
            .focusable()
            .focused($pageFocused)
            .background { MacEditorContentFocus(hasFocus: $macContentHasFocus, pageFocused: pageFocused) }
            #endif
            .onChange(of: accessoryReveal, initial: true) { _, _ in revealAccessory() }
            .onChange(of: missingAccessoryIDs, initial: true) { _, ids in unavailableAccessories(ids) }
            .onAppear {
                // Open with no nav-mode selection. The first ↓ press lands on the
                // top block via `moveCursor(by:)`'s nil-cursor branch.
                if !readOnly {
                    forcePageFocusGrab()
                    installUndoApply()
                    wireEditorCommands()
                } else {
                    wireReadOnlyCommands()
                }
                #if os(macOS)
                if !readOnly { installMacKeyMonitor() }
                #endif
                liveTextSelection.onChange = { [state] range, block in
                    state.noteTextSelection(range.location..<(range.location + range.length), in: block)
                }
                let hadHostFocusRequest = state.hostFocusRequest != nil
                performHostFocusRequest()
                #if os(macOS)
                if !readOnly, !hadHostFocusRequest { startTypingInTitleOnlyPage() }
                #endif
            }
            .onChange(of: state.hostFocusRequest) { _, _ in performHostFocusRequest() }
            .onChange(of: state.editingBlock) { _, _ in settleProvisionalBlock() }
            .onDisappear {
                settleProvisionalBlock(closing: true)
                finishLockedPinch()
                blockActionTask?.cancel()
                blockActionTask = nil
                runningBlockActionID = nil
                runningBlockActionTitle = nil
                document.removeEditorHooks(documentHookToken)
                documentHookToken = nil
                if undoController.document === document {
                    undoController.document = nil
                }
                if document.undoManager === undoController.undoManager {
                    document.undoManager = nil
                }
                #if os(macOS)
                removeMacKeyMonitor()
                #endif
            }
            // Intercept inline `[text](path.md)` / `[text](https://…)` clicks
            // inside read-only `Text` rows. Editor classifies the URL via
            // `resolveReference` — same hook used at render time — and routes
            // internal hits to `host.openDocument`; external URLs fall through
            // to the system browser via `.systemAction`. Live-NSTextView
            // link taps are still owned by the underlying view's click
            // handling — this only catches read-only body text.
            .environment(\.openURL, OpenURLAction { [host, document] url in
                guard let reference = host.resolveReference(from: url, in: document) else { return .systemAction }
                Self.open(reference, at: Self.clickOpenTarget(for: host), host: host)
                return .handled
            })
            .onChange(of: state.currentDropTarget) { _, newValue in
                handleDropTargetChange(newValue)
            }
            .onChange(of: state.sessionState) { oldState, newState in
                if let actionSheet, !Self.actionMenuSurvives(actionSheet, newState) {
                    self.actionSheet = nil
                }
                handleModeChange(from: oldState, to: newState)
            }
            // Single home for the focus-pump dance. `forcePageFocusGrab()`
            // bumps `pageFocusToken`, which lands here and flips
            // `pageFocused` `false → true` across two runloop ticks (a
            // same-value `@FocusState` write is a no-op, so the flip is
            // load-bearing). Replaces five sites that each ran the same
            // double-`DispatchQueue.main.async` directly.
            .onChange(of: pageFocusToken) { _, _ in
                configuration.diagnostics.navkey.debug("focus request token=\(pageFocusToken, privacy: .public) before=\(pageFocused, privacy: .public)")
                pageFocused = false
                DispatchQueue.main.async {
                    pageFocused = true
                    configuration.diagnostics.navkey.debug("focus request applied")
                }
            }
            .onChange(of: pageFocused) { oldValue, newValue in
                configuration.diagnostics.navkey.debug("focus changed from=\(oldValue, privacy: .public) to=\(newValue, privacy: .public)")
            }
            #if os(iOS)
            // On iOS the user can lose editor focus without touching `state.sessionState`
            // (tap outside the editor, keyboard dismiss). `editorFocused` going nil is
            // the only real-time signal — flush so the host saves. macOS doesn't
            // need this: every focus loss there flows through `transferFocus(to: .nav)`,
            // which `handleModeChange` already wires to flush.
            .onChange(of: editorFocused) { old, new in
                if new == nil && old != nil {
                    Task { @MainActor [host, document] in await host.flush(document) }
                }
            }
            #endif
            .onChange(of: state.pendingAppendTicket) { _, _ in
                if !readOnly, let payload = state.takePendingAppend() {
                    appendBlocksFromHost(payload.blocks, actionName: payload.actionName)
                }
            }
            .onKeyPress(keys: [
                .upArrow, .downArrow, .leftArrow, .rightArrow, .return, .escape, .tab,
                KeyEquivalent("\u{19}"),  // NSBackTabCharacter — Shift+Tab on macOS
                .delete,
                KeyEquivalent("\u{8}"),
                KeyEquivalent("\u{7F}"),
                KeyEquivalent("a"),
                KeyEquivalent("c"),
                KeyEquivalent("v"),
                KeyEquivalent("x"),
                KeyEquivalent("k"),
                KeyEquivalent("s"),
                KeyEquivalent("b"),
                KeyEquivalent("i"),
                KeyEquivalent("."),
                KeyEquivalent("["),
                KeyEquivalent("!")
            ], action: handleNavKeyPress)
            .iosEdgeGateNavigateBack()
        }
    }

    func handleEscapeKey() {
        if actionSheet != nil {
            actionSheet = nil
            return
        }
        if bulletMarkerPopoverBlockID != nil {
            bulletMarkerPopoverBlockID = nil
            return
        }
        if let editingBlock = state.editingBlock {
            transferFocus(to: .nav(cursor: editingBlock))
        }
        // Host surfaces can return to an editor that is already navigating.
        forcePageFocusGrab()
    }

    #if os(macOS)
    static func monitoredMacAction(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        isFullscreen: Bool
    ) -> EditorAction? {
        let deviceModifiers = modifiers.intersection(.deviceIndependentFlagsMask)
        if keyCode == 48,
           deviceModifiers.subtracting([.shift, .capsLock]).isEmpty {
            return deviceModifiers.contains(.shift) ? .outdent : .indent
        }

        let isFullscreenEscape =
            keyCode == 53 &&
            deviceModifiers.subtracting(.capsLock).isEmpty &&
            isFullscreen
        return isFullscreenEscape ? .escape : nil
    }

    private func installMacKeyMonitor() {
        guard macKeyMonitor == nil else { return }
        macKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let action = Self.monitoredMacAction(
                keyCode: event.keyCode,
                modifiers: event.modifierFlags,
                isFullscreen: NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
            ) else { return event }
            guard !foreignTextInputHasFocus else { return event }
            guard macContentHasFocus || state.editingBlock != nil || (action == .escape && actionSheet != nil) else {
                return event
            }
            editorCommands.perform(action)
            return nil
        }
    }

    private func removeMacKeyMonitor() {
        if let monitor = macKeyMonitor {
            NSEvent.removeMonitor(monitor)
            macKeyMonitor = nil
        }
    }
    #endif


    // MARK: - Row builder

    /// Returns a `Binding<Block>` that reads the block by id from the live
    /// document and writes it back via `Document.mutate`. Used by the body
    /// in place of the old `$document.blocks[i]` index-based binding.
    private func bindingForBlock(id: BlockID) -> Binding<Block> {
        Binding(
            get: { document.find(id) ?? Block.paragraph(text: AttributedString()) },
            set: { newValue in
                document.mutate(id) { existing in
                    existing.kind = newValue.kind
                    existing.children = newValue.children
                }
            }
        )
    }

    @ViewBuilder
    func rowView(
        for binding: Binding<Block>,
        depth: Int,
        numberingIndex: Int?,
        selectedIDs: Set<BlockID>,
        isProvisionalText: Bool = false,
        provisionalCaretOpacity: Double = 0,
        provisionalCaretArmed: Bool = false,
        landsPinchCaret: Bool = false,
        isFindMatch: Bool = false,
        isCurrentFindMatch: Bool = false
    ) -> some View {
        let block = binding.wrappedValue
        let isRegionRow = document.isRegionBlock(block.id)
        // A region's rows are never edited; they are selected, opened, and
        // dragged like any others.
        let readOnly = self.readOnly || isRegionRow
        // iOS has no nav-mode multi-select — there's no hardware keyboard arrow nav and the
        // blue tint after dismissing the keyboard is just visual noise. Hardcode false to
        // suppress it (the underlying nav state still updates; nothing reads it on iOS).
        #if os(iOS)
        let isSelected = false
        #else
        // AppKit can route navigation keys to the hosting view while SwiftUI's
        // page FocusState remains false after NSTextView relinquishes focus.
        // Use the native editor boundary for both highlight and key ownership.
        // Opening the icon picker moves the cursor to its row only to end text
        // editing; the row is not highlighted while the picker opens.
        let isSelected = macContentHasFocus && state.editingBlock == nil && iconPickerBlockID == nil
            && selectedIDs.contains(block.id)
        #endif
        #if os(iOS)
        // Treat the just-transitioned-away block as still editing for one runloop
        // tick — see `iosTransitioningEditorID`. The row stays mounted but is no
        // longer focused (`editorFocused` already points at the new block), so its
        // `BlockTextEditor` won't fight for first responder.
        let isEditing = !readOnly && (state.editingBlock == block.id || iosTransitioningEditorID == block.id)
        #else
        let isEditing = !readOnly && state.editingBlock == block.id
        #endif
        // The macOS action menu opens in nav mode, where the block is already painted with
        // the nav-selection tint. iOS shows that selection only while the menu is up.
        #if os(iOS)
        let isActionMenuTarget = selectedIDs.contains(block.id)
        #else
        let isActionMenuTarget = false
        #endif

        let blockExternalURLs = collectExternalURLs(in: block.text)
        let relevantLinkPreviews: [URL: LinkPreview] = blockExternalURLs.reduce(into: [:]) { dict, url in
            if let preview = linkPreviews[url] ?? host.cachedLinkPreview(for: url) { dict[url] = preview }
        }

        // The iOS swipe-right action sheet opens via this per-row closure.
        // (macOS reorder + handle tap are now driven page-level by
        // MacPageGestureHost; their per-row closures are gone.)
        let onShowActionSheet: () -> Void = {
            #if os(iOS)
            if actionSheet != nil {
                toggleActionMenuRow(block.id)
            } else {
                transferFocus(to: .nav(cursor: block.id))
                actionSheet = BlockActionSheet(id: block.id)
            }
            #else
            actionSheet = BlockActionSheet(id: block.id)
            #endif
        }

        // Bundle of editor-only bindings/closures, present only on the row
        // currently being edited. Read-only rows pass `editor: nil` and avoid
        // allocating any of this. (`onBlockChange` / `onToggleTodo` stay at
        // the top level — they're also fired by non-editor mutations like the
        // todo-row checkbox toggle.)
        let editing: BlockRow.TextEditing? = isEditing
            ? BlockRow.TextEditing(
                block: binding,
                editorFocused: $editorFocused,
                isActive: state.editingBlock == block.id,
                completionActive: state.completionMenuBlockID == block.id,
                onKey: { key in handleEditorKey(key, blockID: block.id) },
                onAutotransform: { transform, remainingText in
                    applyAutotransform(transform, remainingText: remainingText, blockID: block.id)
                },
                onOpenLink: { url in
                    guard let reference = host.resolveReference(from: url, in: document) else { return false }
                    Self.open(reference, at: clickOpenTarget(), host: host)
                    return true
                },
                onCompletionTriggerChange: { trigger in
                    handleCompletionTriggerChange(trigger, blockID: block.id)
                },
                consumeInitialCursor: { state.takePendingInitialCursor() },
                calloutTriggers: editorCallouts.compactMap(\.trigger)
            )
            : nil

        let rowModel = BlockRowModel(
            block: block,
            depth: depth,
            isPageTitle: isPageTitleBlock(block),
            numberingIndex: numberingIndex,
            isSelected: !self.readOnly && isSelected,
            isEditing: editing != nil,
            isActiveEditor: editing?.isActive ?? false,
            completionActive: editing?.completionActive ?? false,
            isIconPickerPresented: iconPickerBlockID == block.id,
            bulletMarkerSymbol: bulletMarker(for: block)?.systemImage,
            isBulletMarkerPopoverPresented: bulletMarkerPopoverBlockID == block.id,
            calloutSymbol: callout(for: block)?.systemImage,
            calloutTint: callout(for: block)?.tint,
            calloutDone: callout(for: block)?.isDone(block) ?? false,
            calloutToggles: callout(for: block)?.toggles ?? false,
            isCodeDrawnByHost: codeDrawing(for: block) != nil,
            isExpanded: isSectionExpanded(block),
            isDropTarget: state.dropOntoBlockID == block.id,
            isActionMenuTarget: isActionMenuTarget,
            isActionMenuPresented: actionSheet?.id == block.id,
            isPinching: pinchGestureActive,
            isProvisionalText: isProvisionalText,
            isFindMatch: isFindMatch,
            isCurrentFindMatch: isCurrentFindMatch,
            reorderSourceOpacity: reorderSourceOpacity(for: block.id),
            isReorderingThisBlock: state.reorderLift?.ids.contains(block.id) == true,
            isSelectionHandleRow: isSelectionHandleRow(for: block.id),
            isReadOnly: readOnly,
            canReorder: !self.readOnly,
            accessibilityID: accessibilityIdentifier(for: block),
            accessibilityLabelText: accessibilityLabel(for: block),
            documentLookups: resolveDocumentLookups(for: block, host: host, in: document),
            linkPreviews: relevantLinkPreviews,
            provisionalCaretOpacity: provisionalCaretOpacity,
            provisionalCaretArmed: provisionalCaretArmed,
            landsPinchCaret: landsPinchCaret,
            isMuted: isRegionRow
        )
        let rowActions = BlockRowActions(
            editor: editing,
            onBlockChange: { newBlock in if !readOnly { binding.wrappedValue = newBlock } },
            onToggleTodo: { id in
                guard !readOnly else { return }
                mutate("Toggle Todo") {
                    guard let current = document.find(id),
                          case .todo(let text, let done) = current.kind else { return }
                    document.mutate(id) { $0.kind = .todo(text: text, done: !done) }
                }
            },
            onClickAtPoint: { point in
                if toggleIOSActionMenuRowForTap(block.id) { return }
                #if os(macOS)
                if NSEvent.modifierFlags.contains(.shift), selectRange(to: block.id) { return }
                #endif
                if !readOnly { transferFocus(to: .editor(block.id, initialCursor: .point(point))) }
            },
            onToggleExpansion: {
                if toggleIOSActionMenuRowForTap(block.id) { return }
                toggleSectionExpansion(block)
            },
            onHeadingChevronLongPress: {
                handleHeadingChevronLongPress(block)
            },
            onLinkPreviewLoaded: { url, preview in linkPreviews[url] = preview },
            host: host,
            onTapOutsideText: {
                if toggleIOSActionMenuRowForTap(block.id) { return }
                if case .documentLink = block.kind {
                    _ = navigateIntoDocumentLink(block.id)
                    return
                }
                guard !readOnly else { return }
                // Clicks outside the editable text region (markers, paddings) — no
                // position info, cursor lands at end via the editor's default behavior.
                transferFocus(to: .editor(block.id, initialCursor: nil))
            },
            onDocumentLinkIconTap: {
                if toggleIOSActionMenuRowForTap(block.id) { return }
                if readOnly { _ = navigateIntoDocumentLink(block.id) }
                else { openDocumentIconPicker(for: block.id) }
            },
            onActionMenuDismiss: {
                if actionSheet != nil { actionSheet = nil }
            },
            onCompletionMenuDismiss: {
                state.closeCompletionMenu()
            },
            onIconPickerDismiss: {
                if iconPickerBlockID == block.id { iconPickerBlockID = nil }
            },
            onIOSDelete: {
                guard !readOnly else { return }
                let isMultiSelect = isMultiRowSelection(containing: block.id)
                if !isMultiSelect, let blk = document.find(block.id), blk.isHeading {
                    deleteHeadingKeepingChildren(blk.id)
                } else {
                    deleteBlocks(ids: dragIDs(for: block.id), actionName: "Delete")
                }
                showActionToast("Deleted")
            },
            onIOSShowMenu: { if !self.readOnly { onShowActionSheet() } },
            actionMenuContent: { AnyView(blockActionMenuContent(for: block.id)) },
            completionMenuContent: { AnyView(completionMenuContent()) },
            emojiPickerContent: {
                AnyView(EditorEmojiPicker { emoji in
                    selectDocumentIcon(emoji, fromDocumentLinkBlock: block.id)
                })
            },
            onBulletMarkerDismiss: {
                if bulletMarkerPopoverBlockID == block.id { bulletMarkerPopoverBlockID = nil }
            },
            onBulletMarkerTap: {
                if toggleIOSActionMenuRowForTap(block.id) { return }
                openBulletMarkerPopover(block.id)
            },
            bulletMarkerPopoverContent: {
                guard let current = document.find(block.id), let marker = bulletMarker(for: current) else {
                    return AnyView(EmptyView())
                }
                return marker.popover(in: bulletMarkerContext(for: current))
            },
            calloutTrailing: {
                guard let current = document.find(block.id), let callout = callout(for: current) else {
                    return AnyView(EmptyView())
                }
                return callout.trailing(for: current)
            },
            calloutDetail: {
                guard let current = document.find(block.id), let callout = callout(for: current) else { return nil }
                return callout.detail(for: current)
            },
            codeDrawing: { document.find(block.id).flatMap { codeDrawing(for: $0) } },
            codeHighlight: codeHighlight,
            onCalloutToggle: { toggleCallout(block.id) }
        )
        #if os(macOS)
        // Applied whether or not the row has links, so adding one never
        // remounts the row (and its live text view).
        let links = host.documentOpenTargets.isEmpty ? [] : openableLinks(in: block)
        BlockRow(model: rowModel, state: state, actions: rowActions, configuration: configuration)
        .equatable()
        .contextMenu {
            if !links.isEmpty { linkContextMenu(links) }
        }
        #else
        BlockRow(model: rowModel, state: state, actions: rowActions, configuration: configuration)
        .equatable()
        #endif
    }

    func handleHeadingChevronLongPress(_ block: Block) {
        guard isCollapsibleSection(block) else { return }
        Haptics.light(enabled: configuration.isHapticFeedbackEnabled)
        if isSectionExpanded(block) {
            foldAllHeadings()
        } else {
            unfoldAllHeadings()
        }
    }

    #if os(macOS)
    func handleMacHeadingChevronClick(_ block: Block, modifiers: NSEvent.ModifierFlags) {
        let deviceModifiers = modifiers.intersection(.deviceIndependentFlagsMask)
        let isOptionClick = deviceModifiers.contains(.option)
            && deviceModifiers.subtracting([.option, .capsLock]).isEmpty
        if isOptionClick {
            handleHeadingChevronLongPress(block)
        } else {
            toggleSectionExpansion(block)
        }
    }
    #endif

    /// iOS: while the block menu is up, a tap on a row only adds it to the
    /// menu's selection or takes it out. Returns true when it did.
    func toggleIOSActionMenuRowForTap(_ id: BlockID) -> Bool {
        #if os(iOS)
        if actionSheet != nil {
            toggleActionMenuRow(id)
            return true
        }
        #endif
        return false
    }

    /// iOS: the gutter beside a toggle is part of its
    /// disclosure's touch target, as it already is for headings.
    func iosGutterTogglesDisclosure(_ block: Block) -> Bool {
        #if os(iOS)
        switch block.kind {
        case .toggle: return true
        default: return false
        }
        #else
        return false
        #endif
    }

    func shouldBeginIOSReorder(on blockID: BlockID, at location: CGPoint) -> Bool {
        if dragIDs(for: blockID).contains(where: isPageTitleID) {
            return false
        }
        guard let block = document.find(blockID),
              block.isHeading,
              isCollapsibleSection(block),
              let frame = layoutCache.realizedFrame(of: blockID)
        else { return true }

        // iOS headings place their disclosure control in a 28-point trailing
        // column. Reserve a standard 44-point touch target around it so the
        // page-level reorder recognizer does not also lift the heading.
        let chevronHitWidth: CGFloat = 44
        let hitsChevron = location.x >= frame.maxX - chevronHitWidth
            && location.x <= frame.maxX
        return !hitsChevron
    }

    /// Whether the open block menu outlives a session-state change. On the
    /// Mac any change closes it. On iOS the menu's own rows are the nav
    /// selection, so swiping rows in and out must not close it; editing, a
    /// gesture, or losing its row still does.
    static func actionMenuSurvives(_ sheet: BlockActionSheet, _ newState: SessionState) -> Bool {
        #if os(iOS)
        guard case .navigating(let selection, nil) = newState else { return false }
        return selection.blocks.contains(sheet.id)
        #else
        return false
        #endif
    }

    /// Whether `blockID` is one of several selected rows that act together
    /// (drag, delete, the block menu). On iOS the selection is shown, and so
    /// counts, only while the block menu is up; a group left over from an
    /// earlier drop or command never rides along unseen.
    func isMultiRowSelection(containing blockID: BlockID) -> Bool {
        #if os(iOS)
        guard actionSheet != nil else { return false }
        #endif
        return state.selection.count > 1 && state.selection.contains(blockID)
    }

    #if os(iOS)
    /// While the block menu is up, a tap or swipe on a row adds it to the
    /// menu's selection or takes it out; the menu closes once none is left.
    func toggleActionMenuRow(_ id: BlockID) {
        guard let current = actionSheet else { return }
        state.toggleNavSelection(id, in: document)
        actionSheet = current.following(state.selection, in: document)
    }

    /// The way out of the menu's selection, now that taps on rows extend it:
    /// a small X sitting over the menu's top-right corner.
    func actionMenuCloseButton() -> some View {
        Button {
            actionSheet = nil
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close")
        .offset(x: 18, y: -18)
    }

    /// A long-press drags the menu's selected rows when it lands on one of
    /// them, and only the pressed row otherwise.
    func selectForIOSReorderStart(on blockID: BlockID) {
        if !isMultiRowSelection(containing: blockID), state.editingBlock == nil, state.selection.count > 1 {
            state.setCursor(blockID)
        }
    }
    #endif

    func topSelectedBlockID() -> BlockID? {
        // First-in-document-order id within the selection.
        var best: (id: BlockID, order: Int)?
        for id in state.selection {
            guard let order = document.documentOrder(of: id) else { continue }
            if best == nil || order < best!.order {
                best = (id, order)
            }
        }
        return best?.id
    }

    /// Multi-select drag-handle anchor: in a multi-block selection, the handle
    /// appears on the topmost-in-document row only. Single-select / no-select
    /// rows return false here; the hover-driven handle reveal is computed
    /// inside `BlockRow` so hover writes don't invalidate `EditorView.body`.
    private func isSelectionHandleRow(for id: BlockID) -> Bool {
        guard state.selection.count > 1 else { return false }
        return id == topSelectedBlockID()
    }

    /// In-document destinations for the Move-to picker: every heading/toggle
    /// in the current page that is a legal drop target for `moving`. Excludes
    /// the moving subtrees themselves (no self-drops, no cycles) and anything
    /// `Document.canDrop` rejects (heading-containment violations). Result is
    /// in document order with each target's tree depth attached so the picker
    /// can indent rows to surface the page outline.
    func inDocMoveCandidates(excluding moving: [BlockID]) -> [InDocMoveTarget] {
        var excluded: Set<BlockID> = []
        for id in moving { excluded.formUnion(document.subtreeIDs(of: id)) }
        var out: [InDocMoveTarget] = []
        document.walk { block, depth, _ in
            guard !excluded.contains(block.id) else { return }
            let kind: InDocMoveTarget.Kind
            let fallback: String
            switch block.kind {
            case .heading(let level, _):
                kind = .heading(level: level)
                fallback = "Untitled heading"
            case .toggle:
                kind = .toggle
                fallback = "Untitled toggle"
            default:
                return
            }
            let dropTarget = DropPath(parent: block.id, position: block.children.count)
            guard document.canDrop(ids: moving, to: dropTarget) else { return }
            let raw = String(block.text.characters)
            let title = raw.isEmpty ? fallback : raw
            out.append(InDocMoveTarget(id: block.id, title: title, kind: kind, depth: depth))
        }
        return out
    }


    private func accessibilityLabel(for block: Block) -> String {
        let text = accessibilityText(for: block)
        let kind = blockKindLabel(for: block)
        return text.isEmpty ? kind : "\(kind): \(text)"
    }

    private func accessibilityIdentifier(for block: Block) -> String {
        let text = accessibilityText(for: block)
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .joined(separator: "-")
        if text.isEmpty {
            return "block-row-\(block.id.value.uuidString)"
        }
        return "block-row-\(text)"
    }

    private func accessibilityText(for block: Block) -> String {
        switch block.kind {
        case .code(let source, _):
            return source
        case .divider:
            return ""
        case .documentLink(let label, _):
            return String(label.characters)
        case .image(let source, let alt):
            return alt.isEmpty ? source : alt
        default:
            return String(block.text.characters)
        }
    }

    private func blockKindLabel(for block: Block) -> String {
        switch block.kind {
        case .paragraph:
            return "Paragraph"
        case .heading(let level, _):
            return "Heading \(level.rawValue)"
        case .bullet:
            return "Bullet"
        case .numbered:
            return "Numbered item"
        case .todo:
            return "To-do"
        case .quote:
            return "Quote"
        case .code:
            return "Code block"
        case .divider:
            return "Divider"
        case .toggle:
            return "Toggle"
        case .documentLink:
            return "DocumentLink"
        case .image:
            return "Image"
        case .unsupported(_, let display):
            return display
        }
    }

    /// Move the contiguous-or-not set of blocks identified by `ids` so they're
    /// inserted starting at `target` (an index in the *current* document blocks). The
    /// dragged blocks come out of the old positions and go in at `target`, with `target`
    /// adjusted for the count of dragged blocks that came from before it. No-op if the
    /// drop is into the dragged range itself.
    func insertParagraph(at index: Int, focus: Bool = true) {
        insertBlock(.paragraph(text: AttributedString()), at: index, focus: focus)
    }

    /// Insert a top-level block at the given index (paragraph creation,
    /// end-of-page tap). Used where the insertion always targets the
    /// document root.
    func insertBlock(_ newBlock: Block, at index: Int, focus: Bool = true) {
        let position = max(0, min(index, document.children.count))
        insertBlock(newBlock, at: DropPath(parent: nil, position: position), focus: focus)
    }

    /// Tree-aware insert (pinch-open, anywhere in the visible-row stack).
    /// `indent` nests the new block under its previous sibling in the same
    /// undo step; with no previous sibling it stays at `path`.
    func insertBlock(_ newBlock: Block, at path: DropPath, focus: Bool = true, indent: Bool = false) {
        mutate("Insert Block") {
            document.insertSubtree(newBlock, at: path)
            if indent { _ = document.indent(newBlock.id) }
        }
        if focus {
            transferFocus(to: .editor(newBlock.id, initialCursor: nil))
        }
    }

    /// Pick a sensible block kind for a pinch-open insert. Continues
    /// list/quote runs by mirroring the neighbour's kind — above wins, otherwise
    /// below, otherwise paragraph.
    func smartInsertBlock(above: VisibleRowKind?, below: VisibleRowKind?) -> Block {
        if let kind = listLikeTemplate(from: above) { return kind }
        if let kind = listLikeTemplate(from: below) { return kind }
        return .paragraph(text: AttributedString())
    }

    /// If `kind` is a list-like row (bullet/numbered/todo), return a
    /// fresh empty block of the same kind. Tree-depth follows from where the
    /// caller inserts; no per-block indent to copy.
    private func listLikeTemplate(from kind: VisibleRowKind?) -> Block? {
        switch kind {
        case .some(.bullet):
            return .bullet(text: AttributedString())
        case .some(.numbered):
            return .numbered(text: AttributedString())
        case .some(.todo):
            return .todo(text: AttributedString(), done: false)
        default:
            return nil
        }
    }


    /// Same as the previous per-row `onTapOutsideText`: documentLink rows
    /// navigate; everything else enters edit mode at end-of-row.
    private func handleRowClick(blockID: BlockID) {
        guard let block = document.find(blockID) else { return }
        if case .documentLink = block.kind {
            _ = navigateIntoDocumentLink(blockID, at: clickOpenTarget())
            return
        }
        transferFocus(to: .editor(blockID, initialCursor: nil))
    }

    private func selectDocumentIcon(_ emoji: String, fromDocumentLinkBlock blockID: BlockID) {
        // The page's own title holds its icon as its leading emoji.
        if let block = document.find(blockID), isPageTitleBlock(block) {
            iconPickerBlockID = nil
            mutate("Set Icon") {
                document.mutate(blockID) { $0 = $0.withText(TitleIcon.setting(emoji, in: $0.text)) }
            }
            return
        }
        // Re-checked rather than trusted from when the picker opened: the
        // target can go missing, or go read-only, while it is up.
        guard let block = document.find(blockID),
              case .documentLink(_, let reference) = block.kind,
              host.lookupDocument(reference).can(.setIcon) else {
            iconPickerBlockID = nil
            return
        }
        iconPickerBlockID = nil
        Task { @MainActor [host] in
            _ = await host.setDocumentIcon(emoji, for: reference)
        }
    }

    private func openDocumentIconPicker(for blockID: BlockID) {
        if !readOnly, let block = document.find(blockID), isPageTitleBlock(block) {
            transferFocus(to: .nav(cursor: blockID))
            iconPickerBlockID = blockID
            return
        }
        guard let block = document.find(blockID),
              case .documentLink(_, let reference) = block.kind,
              host.lookupDocument(reference).can(.setIcon) else { return }
        transferFocus(to: .nav(cursor: blockID))
        iconPickerBlockID = blockID
    }

    /// Same as the previous per-row drag-handle tap: collapse selection
    /// to this row, open the action menu on the next runloop tick (so
    /// the `.onChange(of: state.sessionState)` clear-handler runs first).
    func handleHandleClick(blockID: BlockID) {
        transferFocus(to: .nav(cursor: blockID))
        DispatchQueue.main.async {
            actionSheet = BlockActionSheet(id: blockID)
        }
    }

    func handleTapBelowRows(at point: CGPoint) {
        // With the host's content between a title and its empty text, a tap there is for the text even
        // while the title is being edited: what is typed next must not land in the title.
        if let editing = state.editingBlock {
            guard belowTitle != nil, isPageTitleID(editing), lastVisibleBlock()?.id == editing else { return }
        }
        // Visible-flat last block: walk visible-flat in reverse to find a row
        // with a known frame. Tap-below-rows always appends at the document
        // root, so we use top-level children's count.
        let visibleLast = lastVisibleBlock()
        guard let lastBlock = visibleLast, let frame = layoutCache.frame(of: lastBlock.id) else {
            insertParagraph(at: document.children.count)
            return
        }
        guard point.y > frame.maxY + 12 else { return }
        insertParagraph(at: document.children.count)
    }

    /// A page that holds only its title (a page just made with Cmd-K or New
    /// Page) opens with a caret on an empty line under the title, so the
    /// keyboard can start typing the body straight away. Any other page, or one
    /// with something of the host's below its title, opens
    /// in navigation mode with nothing selected.
    func startTypingInTitleOnlyPage() {
        guard belowTitle == nil, state.cursor == nil, state.editingBlock == nil else { return }
        var editable: [Block] = []
        document.walk { block, _, _ in
            if !document.isRegionBlock(block.id) { editable.append(block) }
        }
        guard editable.count == 1, let title = editable.first,
              title.headingLevel == .h1,
              document.children.contains(where: { $0.id == title.id })
        else { return }
        // Inserted outside a transaction: no undo step and no save. The first
        // commit of typed text saves it; leaving it empty removes it again.
        let line = Block.paragraph(text: AttributedString())
        guard document.insertSubtree(line, at: DropPath(parent: title.id, position: 0)) else { return }
        layoutCache.invalidateStructure()
        state.provisionalBlock = line.id
        transferFocus(to: .editor(line.id, initialCursor: nil))
    }

    /// Once editing leaves the provisional line (or the page closes), drop it
    /// if it is still empty, without an undo step. When nothing was committed
    /// meanwhile the document is back to what was loaded, so the host has
    /// nothing to save.
    func settleProvisionalBlock(closing: Bool = false) {
        guard let id = state.provisionalBlock, closing || state.editingBlock != id else { return }
        state.provisionalBlock = nil
        if closing { undoController.flushActiveText?() }
        guard let block = document.find(id), case .paragraph(let text) = block.kind,
              text.characters.isEmpty, block.children.isEmpty else { return }
        let undoManager = undoController.undoManager
        undoManager.disableUndoRegistration()
        defer { undoManager.enableUndoRegistration() }
        document.transaction(name: "Remove Empty Line") { _ = document.removeSubtree(id) }
    }

    private func lastVisibleBlock() -> Block? {
        let hidden = hiddenBlockIDs(in: document.displayedChildren)
        var lastVisible: Block?
        document.walk { block, _, _ in
            if !hidden.contains(block.id) { lastVisible = block }
        }
        return lastVisible
    }

    func showActionToast(_ message: String) {
        state.actionToast = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            if state.actionToast == message {
                state.actionToast = nil
            }
        }
    }

    private func isPageTitleBlock(_ block: Block) -> Bool {
        guard case .heading(.h1, _) = block.kind else { return false }
        return isPageTitleID(block.id)
    }

    func isPageTitleID(_ id: BlockID) -> Bool {
        guard document.children.first?.id == id else { return false }
        return document.find(id)?.headingLevel == .h1
    }

    // MARK: - Undo

    /// Top-level nav-mode key handler routed from `.onKeyPress` in the body.
    /// Looks the press up in `Self.navBindings` (declarative table mapping
    /// (key, modifiers) → `EditorAction`) and dispatches via `editorCommands`.
    /// Returns `.ignored` if no binding matches so SwiftUI can pass the press
    /// through to other handlers.
    func handleNavKeyPress(_ press: KeyPress) -> KeyPress.Result {
#if os(macOS)
        guard !foreignTextInputHasFocus else { return .ignored }
        // Keep the cached display gates beside the current native state so a
        // host-specific focus failure can be diagnosed in the running app.
        let window = NSApp.keyWindow
        let responderType = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let nativeContentFocus = MacEditorContentFocus.Probe.isContentResponder(
            window?.firstResponder, in: window?.contentView
        )
        configuration.diagnostics.navkey.debug("focus page=\(pageFocused, privacy: .public) content=\(macContentHasFocus, privacy: .public) appActive=\(NSApp.isActive, privacy: .public) keyWindow=\(window != nil, privacy: .public) nativeContent=\(nativeContentFocus, privacy: .public) responder=\(responderType, privacy: .public)")
#endif
        configuration.diagnostics.navkey.debug("press key=\(String(describing: press.key), privacy: .public) modifiers=\(press.modifiers.rawValue, privacy: .public) cursor=\(String(describing: state.cursor), privacy: .public) selection=\(state.selection.count, privacy: .public) editing=\(String(describing: state.editingBlock), privacy: .public)")
        // The page remains in navigation mode while its icon-picker popover is
        // open. Let the picker's focused search field/grid own every key so
        // Backspace edits the query instead of deleting the selected row.
        guard iconPickerBlockID == nil else { return .ignored }
        guard state.editingBlock == nil else { return .ignored }
        guard let action = Self.navAction(for: press.key, modifiers: press.modifiers) else {
            configuration.diagnostics.navkey.debug("no action matched")
            return .ignored
        }
        configuration.diagnostics.navkey.debug("dispatching action=\(String(describing: action), privacy: .public)")
        editorCommands.perform(action)
        configuration.diagnostics.navkey.debug("after dispatch cursor=\(String(describing: state.cursor), privacy: .public) selection=\(state.selection.count, privacy: .public)")
        return .handled
    }

    /// Pure-function lookup against `Self.navBindings`. Tests dispatch to
    /// this directly — `KeyPress` has no public init, so the per-press
    /// matcher takes the (key, modifiers) pair instead.
    ///
    /// Only Shift/Control/Option/Command are matched. `.numericPad` and
    /// `.function` come pre-set on macOS arrow / function keys (rawValue
    /// 96 = .function | .numericPad on every arrow press), and `.capsLock`
    /// reflects keyboard state, not user intent — leaving any of those in
    /// the comparison breaks every arrow binding because they're declared
    /// with `modifiers: []`.
    static func navAction(for key: KeyEquivalent, modifiers: EventModifiers) -> EditorAction? {
        let userModifiers: EventModifiers = [.shift, .control, .option, .command]
        let pressModifiers = modifiers.intersection(userModifiers)
        for binding in navBindings where binding.key == key && binding.modifiers == pressModifiers {
            return binding.action
        }
        return nil
    }

    /// `(KeyEquivalent, EventModifiers) → EditorAction` row.
    /// `modifiers` is matched exactly (not via `contains`), so Cmd-B does NOT
    /// fire a binding declared for Cmd-Shift-B.
    struct NavKeyBinding {
        let key: KeyEquivalent
        let modifiers: EventModifiers
        let action: EditorAction
    }

    /// All keyboard chords handled in nav mode. Order doesn't matter — each
    /// key+modifier combo is unique. To wire a new shortcut: add a row here,
    /// an `EditorAction` case, and a switch arm in `wireEditorCommands`.
    static let navBindings: [NavKeyBinding] = [
        // Cmd shortcuts
        .init(key: "[", modifiers: .command, action: .navigateBack),
        .init(key: "a", modifiers: .command, action: .selectAll),
        .init(key: "c", modifiers: .command, action: .copySelection),
        .init(key: "v", modifiers: .command, action: .pasteFromPasteboard),
        .init(key: "x", modifiers: .command, action: .cutSelection),
        .init(key: "b", modifiers: .command, action: .toggleInlineMark(.bold)),
        .init(key: "i", modifiers: .command, action: .toggleInlineMark(.italic)),
        .init(key: "s", modifiers: [.command, .shift], action: .toggleInlineMark(.strikethrough)),
        .init(key: "/", modifiers: .command, action: .openBlockActionMenu),
        .init(key: "k", modifiers: .command, action: .toggleLinkOrDocument),
        .init(key: .return, modifiers: .command, action: .newBlockBelow),

        // Delete (forward-delete + macOS backspace + iOS DEL)
        .init(key: .delete, modifiers: [], action: .deleteSelection),
        .init(key: KeyEquivalent("\u{8}"), modifiers: [], action: .deleteSelection),
        .init(key: KeyEquivalent("\u{7F}"), modifiers: [], action: .deleteSelection),

        // Tab — indent / outdent. Shift+Tab usually arrives as a distinct
        // BackTab character (U+0019), but some paths report .tab + .shift.
        // Bind both so indent/outdent stay symmetric in nav mode.
        .init(key: .tab, modifiers: [], action: .indent),
        .init(key: .tab, modifiers: .shift, action: .outdent),
        .init(key: KeyEquivalent("\u{19}"), modifiers: [], action: .outdent),
        .init(key: KeyEquivalent("\u{19}"), modifiers: .shift, action: .outdent),

        // Arrows — modifier-aware action.
        .init(key: .upArrow, modifiers: [], action: .moveCursor(delta: -1)),
        .init(key: .upArrow, modifiers: .shift, action: .extendSelection(delta: -1)),
        .init(key: .upArrow, modifiers: .option, action: .moveBlockUp),
        .init(key: .downArrow, modifiers: [], action: .moveCursor(delta: +1)),
        .init(key: .downArrow, modifiers: .shift, action: .extendSelection(delta: +1)),
        .init(key: .downArrow, modifiers: .option, action: .moveBlockDown),
        .init(key: .leftArrow, modifiers: [], action: .navLeftArrow),
        .init(key: .rightArrow, modifiers: [], action: .navRightArrow),

        // Single keys
        .init(key: .return, modifiers: [], action: .enterEditOrOpenDocument),
        .init(key: .escape, modifiers: [], action: .escape),
        // `!` filters the selection through a shell command, as in Vim.
        // Shift is part of typing it, so either report counts.
        .init(key: "!", modifiers: [], action: .filterThroughCommand),
        .init(key: "!", modifiers: .shift, action: .filterThroughCommand),
    ]

    /// Wrap a structural mutation so its inverse is registered with the
    /// document's `undoManager`. Callers must only call `mutate` when actually
    /// changing something — the helper doesn't equality-check.
    ///
    /// Thin wrapper over `undoController.transaction(...)`: that handles
    /// flushing in-flight text via `preMutation`, snapshotting `[Block]`
    /// for undo, enforcing heading containment, computing the pre→post
    /// diff, and firing `Document.didCommitTransaction` (wired in
    /// `installUndoApply` to forward the ops to `host.persistCommit`).
    /// Typing goes through the same transaction path from `commitLiveText`,
    /// so this is just the structural-mutation entry point — the document
    /// is the single emission point for both flavours.
    ///
    /// The transaction's `before` snapshot is captured pre-`preMutation`,
    /// so any typing flush triggered by the live editor on commit gets
    /// folded into the same diff as the structural change — one emission,
    /// one atomic undo step covering "the in-flight typing plus the
    /// structural op the user just invoked."
    func mutate(_ name: String, persistenceDelay: Duration? = nil, _ change: () -> Void) {
        guard !readOnly else { return }
        undoController.transaction(name: name, persistenceDelay: persistenceDelay) { change() }
    }

    /// Consume a host-supplied append payload (via `EditorState.appendBlocks`).
    /// Mutates with undo, then puts the nav-mode cursor on the last appended
    /// block so the user lands on what was just inserted.
    func appendBlocksFromHost(_ blocks: [Block], actionName: String) {
        guard !blocks.isEmpty else { return }
        mutate(actionName) {
            document.children.append(contentsOf: blocks)
        }
        if let lastID = blocks.last?.id {
            transferFocus(to: .nav(cursor: lastID))
        }
    }

    // Command and undo wiring (`wireEditorCommands`, `installUndoApply`,
    // `activeContainedTextView`, `runDualMode`) lives in EditorView+Wiring.swift.

    // MARK: - Selection state helpers

    /// Collapse selection to a single block. The next Shift-extend will pivot off this block.
    func setCursor(_ id: BlockID) {
        state.setCursor(id)
    }

    private func clearCursor() {
        state.clearCursor()
    }

    /// Where focus should land. Both cases are model-shaped — they describe what the
    /// next `state.sessionState` should be. The actual SwiftUI focus state (`pageFocused`,
    /// `editorFocused`) and AppKit first-responder updates are derived from the
    /// resulting mode change in `handleModeChange`, so callers never write focus
    /// state directly.
    enum FocusTarget {
        case editor(BlockID, initialCursor: InitialCursorTarget?)
        case nav(cursor: BlockID?)
    }

    /// Single named operation for any focus hand-off between nav mode and an editor
    /// (or vice versa). The canonical primitive — call sites name a target and let
    /// the helper handle the order of operations. Synchronously commits any active
    /// editor's live text, mutates `state.sessionState`, and lets `.onChange(of: state.sessionState)`
    /// (→ `handleModeChange`) derive the SwiftUI/AppKit focus update.
    func transferFocus(to target: FocusTarget) {
        // Commit in-flight editor text into the model before mutating mode. The state
        // change unmounts the active BlockTextEditor; a binding write during teardown
        // doesn't reliably reach the freshly-rendered read-only Text — see
        // `flushActiveText`.
        undoController.flushActiveText?()

        switch target {
        case .editor(let id, let initialCursor):
            // A command can create/focus a child of a closed heading. Never
            // mount the live text editor on a row the page is hiding.
            revealHiddenBlocks([id])
            // Soft lookup: only redirect to nav on POSITIVE confirmation that the
            // block is non-editable. On absence we assume editable and proceed.
            // SwiftUI snapshots `document.children` at last view-render time and
            // doesn't re-read it within the same event handler, so a block that
            // was just inserted via `mutate(...)` won't appear in
            // `document.blocks` until SwiftUI re-renders. A hard guard here would
            // silently bail for that exact (common) case — Cmd+Return creating a
            // new row was the canonical bug.
            if let block = document.find(id) {
                if document.isRegionBlock(id) {
                    transferFocus(to: .nav(cursor: id))
                    return
                }
                switch block.kind {
                case .code, .divider, .documentLink:
                    transferFocus(to: .nav(cursor: id))
                    return
                default:
                    break
                }
            }
            #if os(iOS)
            // Set BEFORE the sessionState mutation so the next body render sees
            // both new values together. Driving this from .onChange(of: state.sessionState)
            // fires too late — the old row unmounts in the first render that
            // sees the new mode, before .onChange runs. See `iosTransitioningEditorID`.
            if case .editing(let oldID, _) = state.sessionState, oldID != id {
                iosTransitioningEditorID = oldID
                DispatchQueue.main.async { iosTransitioningEditorID = nil }
            }
            #endif
            state.enterEditMode(on: id, initialCursor: initialCursor)

        case .nav(let cursor):
            #if os(macOS)
            // End native ownership before requesting SwiftUI page focus. In
            // fullscreen, Escape arrives through the local monitor and never
            // visits NSTextView.cancelOperation.
            macActiveTextView.view?.relinquishFocus()
            #endif
            state.exitEditModeWithoutCursor()
            // Same soft-lookup tolerance: trust the caller. `state.revalidate` cleans
            // up dangling cursor IDs against the current block set on undo/redo.
            if let cursor {
                state.setCursor(cursor)
            }
        }
    }

    /// Single source of truth for keeping SwiftUI focus, AppKit first responder, and
    /// the host's `flush()` callback in sync with `state.sessionState`. Driven from
    /// `.onChange(of: state.sessionState)` so any path that mutates state (clicks,
    /// key handlers, undo/redo, …) gets focus right automatically — no caller has
    /// to remember to flip `pageFocused`.
    func handleModeChange(from oldState: SessionState, to newState: SessionState) {
        let wasEditing: Bool = { if case .editing = oldState { return true } else { return false } }()
        configuration.diagnostics.mode.debug("from=\(String(describing: oldState), privacy: .public) to=\(String(describing: newState), privacy: .public)")

        switch newState {
        case .editing(let id, _):
            // Same block, only its @ or emoji menu changed: focus is already
            // right. Writing the focus values again makes SwiftUI park first
            // responder on the window for a frame, and a key typed in that
            // frame beeps instead of reaching the text.
            if case .editing(let oldID, _) = oldState, oldID == id { break }
            editorFocused = id
            pageFocused = false
            #if os(macOS)
            // Synchronous AppKit grab if the NSTextView is already mounted (e.g. when
            // re-focusing via Esc → click; or transferring between editors). When the
            // row hasn't mounted yet (new-block insertion), this is a no-op and the
            // NSTextView's `viewDidMoveToWindow` `wantsFocus` async path takes over.
            macActiveTextView.makeFirstResponder(for: id)
            #endif
            // iOS inter-block overlap (`iosTransitioningEditorID`) is set inside
            // `transferFocus` BEFORE the sessionState mutation, not here — .onChange
            // fires after the render that picks up the new state, which is too late.
        case .navigating:
            editorFocused = nil
            #if os(macOS)
            macActiveTextView.view?.relinquishFocus()
            #endif
            // Only re-grab page focus on real edit→nav transitions. .onChange fires on
            // intra-nav selection changes (cursor moves, extends) and gesture ticks
            // too; re-grabbing every time would steal focus from menus and sheets.
            if wasEditing {
                forcePageFocusGrab()
                Task { @MainActor [host, document] in await host.flush(document) }
            }
        }

        // Consume unconditionally (on every platform) so the flag can't go
        // stale on iOS. A selection repaired by `revalidate` is not user
        // navigation — don't autoscroll to the fallback cursor.
        let selectionWasRepaired = state.consumeSelectionRepairFlag()
        #if os(macOS)
        // Reorder/pinch ticks also flow through sessionState. During those
        // gestures the nav cursor still points at the source row; keeping it
        // visible would fight user-driven scroll and snap the viewport back
        // toward the drag origin.
        let gestureInvolved = oldState.hasActiveGesture || newState.hasActiveGesture
        if !selectionWasRepaired && !gestureInvolved {
            ensureCursorVisible()
        }
        #else
        _ = selectionWasRepaired
        #endif
    }

    #if os(macOS)
    /// Scroll the page so the nav-mode cursor's row is in view — but only if
    /// it isn't already. Arrow nav within the visible region produces no page
    /// motion; nav that walks the cursor off-screen scrolls just enough to
    /// bring it back. Called from `handleModeChange` so every mode-changing
    /// path (arrow, Shift+arrow, paste, undo, …) keeps cursor and viewport
    /// in lockstep.
    ///
    /// `layoutCache.frame(of:)` returns synthetic frames in
    /// `PageHoverCoordinateSpace` — `frame.minY` is the row's offset from the
    /// viewport top, so we can decide visibility by comparing directly against
    /// `[topInset, viewportH-bottomInset]`. That check reads a *single* geometry
    /// source (the LazyVStack's `onGeometryChange`-fed origin) plus the stable
    /// viewport insets, so it stays self-consistent.
    ///
    /// The actual scroll is delegated to `scrollPosition.scrollTo(id:)`, which
    /// SwiftUI resolves atomically against the `.scrollTargetLayout()` on the row
    /// stack. We deliberately do NOT compute a target offset from
    /// `contentOffsetY` + `frame.minY`: those are two independently-updated
    /// geometry channels, and `offset + (frame.minY - edge)` is only correct when
    /// both are sampled at the same scroll position (the offset terms cancel). A
    /// programmatic scroll makes one channel lag the other by a frame, breaking
    /// the cancellation; because the error fed back into the next computation, the
    /// viewport oscillated between the right place and a wrong one on alternating
    /// arrow presses. Letting SwiftUI own the offset removes both the second
    /// source and the feedback loop.
    func ensureCursorVisible() {
        guard case .navigating(let sel, _) = state.sessionState, let cursor = sel.cursor else { return }
        let viewportH = scrollMetrics.viewportHeight
        guard viewportH > 0 else { return }
        // Row frames and the container height already leave out a
        // toolbar's content inset on the Mac.
        let visibleTop: CGFloat = 0
        let visibleBottom = viewportH
        guard let frame = layoutCache.frame(of: cursor) else {
            // Unmeasured (off-screen, not yet materialized) — direction unknown,
            // so center the target.
            scrollPosition.scrollTo(id: cursor, anchor: .center)
            return
        }
        if frame.minY >= visibleTop && frame.maxY <= visibleBottom {
            return
        }
        // Align to whichever edge the row overran — flush to the top when it sits
        // above the viewport, flush to the bottom when below. For a row just past
        // the edge this is the minimal scroll; for a far jump it brings the row to
        // the nearer edge.
        let anchor: UnitPoint = frame.minY < visibleTop ? .top : .bottom
        scrollPosition.scrollTo(id: cursor, anchor: anchor)
    }
    #endif

    /// Request a re-grab of page focus. Bumps a token that the body's
    /// `.onChange(of: pageFocusToken)` observes; the actual `false → true`
    /// flip on the next runloop tick happens there. Using a token instead
    /// of writing `pageFocused` directly means a same-value re-grab still
    /// fires (a same-value `@FocusState` write is a no-op).
    func forcePageFocusGrab() {
        pageFocusToken &+= 1
    }

    /// Nav-mode →: check todos in the selection, otherwise enter a selected documentLink
    /// or open the collapsible section under the cursor.
    @discardableResult
    func handleNavRightArrow() -> Bool {
        if setTodoDoneOnSelection(true) { return true }
        guard let id = state.cursor, state.selection.count == 1 else { return false }
        if navigateIntoDocumentLink(id) { return true }
        guard let block = document.find(id),
              isCollapsibleSection(block) else { return false }
        withAnimation(.easeInOut(duration: 0.15)) {
            expandSection(block)
        }
        // Re-attach AppKit first responder: expansion-state mutation rebuilds
        // the VStack inside an animation transaction and drops it. `pageFocused`
        // stays `true`, so a same-value setter is a no-op.
        forcePageFocusGrab()
        return true
    }

    /// Nav-mode ←: uncheck todos in the selection, otherwise close the current section if
    /// expanded, otherwise close the innermost enclosing collapsible section and move the
    /// selection there.
    @discardableResult
    func handleNavLeftArrow() -> Bool {
        if setTodoDoneOnSelection(false) { return true }
        guard let id = state.cursor, state.selection.count == 1 else { return false }
        guard let cursorBlock = document.find(id) else { return false }

        if isSectionExpanded(cursorBlock) {
            withAnimation(.easeInOut(duration: 0.15)) {
                collapseSection(cursorBlock)
            }
            forcePageFocusGrab()
            return true
        }

        guard let parentID = enclosingCollapsibleSectionID(forBlockID: id),
              let parent = document.find(parentID) else { return false }
        withAnimation(.easeInOut(duration: 0.15)) {
            collapseSection(parent)
        }
        setCursor(parentID)
        forcePageFocusGrab()
        return true
    }

    /// Toggle strikethrough across every text-bearing block the user has explicitly
    /// selected — parent rows only, never the implicit section children. If all of them
    /// are already fully struck, remove strikethrough; otherwise add it uniformly. Skips
    /// blocks without an `AttributedString` body (code/divider/documentLink). Returns `true` if it acted.
    func toggleStrikethroughOnSelection() -> Bool {
        toggleInlineMarkOnSelection(
            attribute: InlineAttributes.StrikethroughAttribute.self,
            setLabel: "Strikethrough",
            clearLabel: "Remove Strikethrough"
        )
    }

    /// Toggle bold across every text-bearing block the user has explicitly selected.
    /// Parent-only — does not expand to section children. See
    /// `toggleStrikethroughOnSelection` for the shared semantics.
    func toggleBoldOnSelection() -> Bool {
        toggleInlineMarkOnSelection(
            attribute: InlineAttributes.BoldAttribute.self,
            setLabel: "Bold",
            clearLabel: "Remove Bold"
        )
    }

    /// Toggle italic across every text-bearing block the user has explicitly selected.
    /// Parent-only — does not expand to section children.
    func toggleItalicOnSelection() -> Bool {
        toggleInlineMarkOnSelection(
            attribute: InlineAttributes.ItalicAttribute.self,
            setLabel: "Italic",
            clearLabel: "Remove Italic"
        )
    }

    private func toggleInlineMarkOnSelection<K: AttributedStringKey>(
        attribute: K.Type,
        setLabel: String,
        clearLabel: String
    ) -> Bool where K.Value == Bool {
        let targetIDs = state.selection.compactMap { id -> BlockID? in
            guard let block = document.find(id) else { return nil }
            switch block.kind {
            case .paragraph, .heading, .bullet, .numbered, .todo, .quote, .toggle:
                return id
            case .code, .divider, .documentLink, .image, .unsupported:
                return nil
            }
        }
        guard !targetIDs.isEmpty else { return false }

        var sawAnyText = false
        var allMarked = true
        for id in targetIDs {
            guard let block = document.find(id) else { continue }
            let text = block.text
            if text.runs.isEmpty { continue }
            sawAnyText = true
            for run in text.runs {
                if run[K.self] != true {
                    allMarked = false
                    break
                }
            }
            if !allMarked { break }
        }
        guard sawAnyText else { return false }
        let newValue = !allMarked

        mutate(newValue ? setLabel : clearLabel) {
            for id in targetIDs {
                document.mutate(id) { block in
                    var text = block.text
                    let range = text.startIndex..<text.endIndex
                    if range.lowerBound < range.upperBound {
                        text[range][K.self] = newValue
                        block = block.withText(text)
                    }
                }
            }
        }
        return true
    }

    /// If every block in the current selection is a `.todo`, set their `done` state to
    /// `done` (skipping any that already match). Returns `true` if it acted.
    private func setTodoDoneOnSelection(_ done: Bool) -> Bool {
        let targetIDs = Array(state.selection)
        guard !targetIDs.isEmpty else { return false }
        let allTodos = targetIDs.allSatisfy { id in
            if let block = document.find(id), case .todo = block.kind { return true }
            return false
        }
        guard allTodos else { return false }
        let needsChange = targetIDs.contains { id in
            if let block = document.find(id), case .todo(_, let currentDone) = block.kind {
                return currentDone != done
            }
            return false
        }
        guard needsChange else { return true }
        mutate(done ? "Check" : "Uncheck") {
            for id in targetIDs {
                document.mutate(id) { block in
                    if case .todo(let text, _) = block.kind {
                        block.kind = .todo(text: text, done: done)
                    }
                }
            }
        }
        return true
    }

    /// Innermost collapsible-section ancestor of `blockID`. Walks the parent
    /// chain and returns the first heading/toggle encountered.
    private func enclosingCollapsibleSectionID(forBlockID blockID: BlockID) -> BlockID? {
        var current: BlockID? = document.parent(of: blockID)
        while let id = current {
            if let block = document.find(id), isCollapsibleSection(block) {
                return id
            }
            current = document.parent(of: id)
        }
        return nil
    }

    /// IDs of blocks that should be hidden from rendering and from arrow-nav because they
    /// live inside a collapsed section. The section row itself is always visible; only its
    /// body (subsequent blocks at greater indent) is hidden when collapsed.
    /// Thin wrapper around the file-scope walker in `BlockLayoutCache.swift`;
    /// supplies `isCollapsedSection` so the walker doesn't need a reference
    /// to `EditorState`.
    func hiddenBlockIDs(in blocks: [Block]) -> Set<BlockID> {
        Quagmire.hiddenBlockIDs(in: blocks, isCollapsed: isCollapsedSection)
    }

    /// Parent-body read path for the visible row projection. Route it through
    /// the same cache the gestures hit, while retaining an explicit observable
    /// dependency on expansion state.
    /// Active row projection before a move removes its source subtree. Shared
    /// by rendering, source-slot seeding, and per-tick destination resolution
    /// so all three operate on the identical outline/ordinary row sequence.
    func rowsBeforeReorderSourceRemoval(snapshot: [Block]) -> [VisibleRow] {
        _ = state.structureRevision
        if let level = state.reorderLift?.outlineHeadingLevel {
            return layoutCache.currentHeadingOutlineRows(
                snapshot: snapshot,
                through: level,
                isCollapsed: isCollapsedSection
            )
        }
        return layoutCache.currentVisibleRows(
            snapshot: snapshot,
            isCollapsed: isCollapsedSection
        ).rows
    }

    /// Moving rows are absent from the live stack, so the source closes as
    /// soon as the lift appears. Option-copy keeps originals in place.
    func projectedRowsForActiveReorder(_ rows: [VisibleRow]) -> [VisibleRow] {
        guard let lift = state.reorderLift, !lift.isCopy else { return rows }
        return visibleRowsRemoving(lift.draggedSubtreeIDs, from: rows)
    }

    func visibleRowsForRendering(snapshot: [Block]) -> [VisibleRow] {
        projectedRowsForActiveReorder(rowsBeforeReorderSourceRemoval(snapshot: snapshot))
    }

    func isCollapsibleSection(_ block: Block) -> Bool {
        switch block.kind {
        case .heading:
            return !isPageTitleBlock(block)
        case .toggle:
            return true
        default:
            return false
        }
    }

    func isCollapsedSection(_ block: Block) -> Bool {
        switch block.kind {
        case .heading:
            return !isPageTitleBlock(block) && state.collapsedHeadings.contains(block.id)
        case .toggle:
            return !state.expandedToggles.contains(block.id)
        default:
            return false
        }
    }

    func isCollapsedSection(id: BlockID, kind: VisibleRowKind) -> Bool {
        switch kind {
        case .heading:
            return !isPageTitleID(id) && state.collapsedHeadings.contains(id)
        case .toggle:
            return !state.expandedToggles.contains(id)
        default:
            return false
        }
    }

    func isSectionExpanded(_ block: Block) -> Bool {
        switch block.kind {
        case .heading:
            return isCollapsibleSection(block) && !state.collapsedHeadings.contains(block.id)
        case .toggle:
            return state.expandedToggles.contains(block.id)
        default:
            return false
        }
    }

    private func expandSection(_ block: Block) {
        switch block.kind {
        case .heading:
            state.collapsedHeadings.remove(block.id)
        case .toggle:
            state.expandedToggles.insert(block.id)
        default:
            break
        }
    }

    private func collapseSection(_ block: Block) {
        switch block.kind {
        case .heading where !isPageTitleBlock(block):
            state.collapsedHeadings.insert(block.id)
        case .toggle:
            state.expandedToggles.remove(block.id)
        default:
            break
        }
    }

    func toggleSectionExpansion(_ block: Block) {
        guard isCollapsibleSection(block) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            if isSectionExpanded(block) {
                repairFocusBeforeHidingDescendants(of: block)
                collapseSection(block)
            } else {
                expandSection(block)
            }
        }
    }

    private func repairFocusBeforeHidingDescendants(of block: Block) {
        let descendants = document.subtreeIDs(of: block.id).subtracting([block.id])
        let hidesEditor = state.editingBlock.map(descendants.contains) == true
        let hidesSelection = !state.selection.isDisjoint(with: descendants)
        if hidesEditor || hidesSelection {
            transferFocus(to: .nav(cursor: block.id))
        }
    }

    private var collapsibleHeadingIDs: Set<BlockID> {
        var result: Set<BlockID> = []
        document.walk { block, _, _ in
            if block.isHeading, isCollapsibleSection(block) {
                result.insert(block.id)
            }
        }
        return result
    }

    var canFoldAllHeadings: Bool {
        !collapsibleHeadingIDs.isSubset(of: state.collapsedHeadings)
    }

    var canUnfoldAllHeadings: Bool {
        !state.collapsedHeadings.isDisjoint(with: collapsibleHeadingIDs)
    }

    func foldAllHeadings() {
        let headings = collapsibleHeadingIDs
        guard !headings.isEmpty, !headings.isSubset(of: state.collapsedHeadings) else { return }

        let hiddenAfterFold = Quagmire.hiddenBlockIDs(in: document.displayedChildren) { block in
            if block.isHeading, headings.contains(block.id) { return true }
            return isCollapsedSection(block)
        }
        let affectedID: BlockID? = {
            if let editing = state.editingBlock, hiddenAfterFold.contains(editing) { return editing }
            if let cursor = state.cursor, hiddenAfterFold.contains(cursor) { return cursor }
            var first: BlockID?
            document.walk { block, _, _ in
                if first == nil,
                   state.selection.contains(block.id),
                   hiddenAfterFold.contains(block.id) {
                    first = block.id
                }
            }
            return first
        }()
        if let affectedID,
           let target = visibleHeadingAncestor(of: affectedID, hidden: hiddenAfterFold) {
            transferFocus(to: .nav(cursor: target))
        }

        withAnimation(.easeInOut(duration: 0.15)) {
            state.collapsedHeadings = headings
        }
        forcePageFocusGrab()
    }

    func unfoldAllHeadings() {
        guard canUnfoldAllHeadings else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            state.collapsedHeadings.removeAll()
        }
        forcePageFocusGrab()
    }

    private func visibleHeadingAncestor(of blockID: BlockID, hidden: Set<BlockID>) -> BlockID? {
        var current: BlockID? = blockID
        while let id = current {
            if let block = document.find(id),
               block.isHeading,
               isCollapsibleSection(block),
               !hidden.contains(id) {
                return id
            }
            current = document.parent(of: id)
        }
        return nil
    }

    /// Expand any closed heading/toggle ancestors so every id in `ids` is
    /// visible. Called after explicit indent/outdent commands that can land a
    /// selected block inside a collapsed container — without this, the selection
    /// is preserved by id but invisible to the user.
    /// Iterates: each pass expands one closed ancestor per still-hidden id; nested
    /// containers converge in O(depth).
    func revealHiddenBlocks(_ ids: Set<BlockID>) {
        guard !ids.isEmpty else { return }
        var safety = 16
        while safety > 0 {
            safety -= 1
            let hidden = hiddenBlockIDs(in: document.displayedChildren)
            var didExpand = false
            for id in ids where hidden.contains(id) {
                // Walk up the parent chain looking for the closest collapsed
                // collapsible ancestor.
                var ancestorID = document.parent(of: id)
                while let aid = ancestorID {
                    if let block = document.find(aid),
                       isCollapsibleSection(block),
                       !isSectionExpanded(block) {
                        expandSection(block)
                        didExpand = true
                        break
                    }
                    ancestorID = document.parent(of: aid)
                }
            }
            if !didExpand { break }
        }
    }

    /// Body's entry into the file-scope visible-row walker. Routes
    /// through the layout cache so a sequence of body re-evaluations
    /// over a structurally-stable document reuses one walk. Drag-reorder
    /// and pinch read from the same cache via `currentVisibleRows(...)`.
    func computeVisibleLayout(snapshot: [Block], hidden: Set<BlockID>) -> [VisibleRow] {
        Quagmire.computeVisibleLayout(snapshot: snapshot, hidden: hidden, isCollapsed: isCollapsedSection)
    }

    /// Preorder flat view of every block in the tree. Cheap derived
    /// representation used by keyboard cursor nav. NOT a snapshot — caller
    /// reads it once per event.
    private func preorderFlat() -> [Block] {
        var out: [Block] = []
        document.walk { block, _, _ in out.append(block) }
        return out
    }

    /// Hop into the previous (delta < 0) or next (delta > 0) editable block in
    /// preorder, skipping non-text-bearing kinds. Lands the cursor at end of the
    /// previous block when going left, offset 0 when going right.
    private func exitEditHorizontal(_ blockID: BlockID, by delta: Int) -> KeyPress.Result {
        let blocks = preorderFlat().filter { !document.isRegionBlock($0.id) }
        let hidden = hiddenBlockIDs(in: document.displayedChildren)
        let visible = blocks.filter { !hidden.contains($0.id) }
        guard let start = visible.firstIndex(where: { $0.id == blockID }) else { return .ignored }
        var i = start + delta
        while i >= 0, i < visible.count {
            let candidate = visible[i]
            switch candidate.kind {
            case .paragraph, .heading, .bullet, .numbered, .todo, .quote, .toggle:
                let cursor: InitialCursorTarget = (delta < 0)
                    ? .offset(candidate.text.characters.count)
                    : .offset(0)
                transferFocus(to: .editor(candidate.id, initialCursor: cursor))
                return .handled
            case .code, .divider, .documentLink, .image, .unsupported:
                i += delta
            }
        }
        return .ignored
    }

    /// Move the cursor by `delta` rows; collapse to a single-block selection at the new cursor.
    /// Skips blocks hidden inside collapsed sections.
    func moveCursor(by delta: Int) {
        let blocks = preorderFlat()
        guard !blocks.isEmpty else { return }
        let hidden = hiddenBlockIDs(in: document.displayedChildren)
        let visible = blocks.filter { !hidden.contains($0.id) }
        guard !visible.isEmpty else { return }
        if state.cursor == nil {
            // Fresh document or post-Esc: first ↓ lands on the top row,
            // first ↑ on the bottom row.
            setCursor(visible[delta > 0 ? 0 : visible.count - 1].id)
            return
        }
        let currentIndex = state.cursor.flatMap { id in visible.firstIndex(where: { $0.id == id }) } ?? 0
        let nextIndex = max(0, min(visible.count - 1, currentIndex + delta))
        setCursor(visible[nextIndex].id)
    }

    /// Extend the selection in the direction of `delta`. The anchor stays put; the cursor
    /// moves by outline sections so extending over a parent consumes its descendants as
    /// real selection.
    func extendSelection(by delta: Int) {
        let blocks = preorderFlat()
        guard !blocks.isEmpty else { return }

        let initialAnchor = state.anchor ?? state.cursor ?? blocks.first?.id
        let initialCursor = state.cursor ?? initialAnchor

        guard let anchorID = initialAnchor, let cursorID = initialCursor,
              let anchorIndex = blocks.firstIndex(where: { $0.id == anchorID }),
              let cursorIndex = blocks.firstIndex(where: { $0.id == cursorID }) else { return }

        let nextIndex = outlineSelectionStep(from: cursorIndex, anchoredAt: anchorIndex, by: delta, blocks: blocks)
        let newCursor = blocks[nextIndex].id

        let lo = min(anchorIndex, nextIndex)
        let hi = max(anchorIndex, nextIndex)
        let newSelection = Set(blocks[lo...hi].map { $0.id })
        state.setNavSelection(blocks: newSelection, anchor: anchorID, cursor: newCursor)
    }

    /// Shift-click: select every row from the selection's anchor (or the row
    /// being edited) through `blockID`, in document order. Returns false when
    /// there is nothing to anchor on, so the click acts as a plain click.
    func selectRange(to blockID: BlockID) -> Bool {
        guard let anchorID = state.anchor ?? state.cursor ?? state.editingBlock,
              anchorID != blockID || state.editingBlock != nil else { return false }
        let blocks = preorderFlat()
        guard let anchorIndex = blocks.firstIndex(where: { $0.id == anchorID }),
              let targetIndex = blocks.firstIndex(where: { $0.id == blockID }) else { return false }
        if state.editingBlock != nil {
            transferFocus(to: .nav(cursor: anchorID))
        }
        let hidden = hiddenBlockIDs(in: document.displayedChildren)
        let range = blocks[min(anchorIndex, targetIndex)...max(anchorIndex, targetIndex)]
        let selection = Set(range.map(\.id).filter { !hidden.contains($0) })
        state.setNavSelection(blocks: selection, anchor: anchorID, cursor: blockID)
        return true
    }

    /// Cmd-A in navigation mode: every visible row.
    func selectAllBlocks() {
        let hidden = hiddenBlockIDs(in: document.displayedChildren)
        let visible = preorderFlat().map(\.id).filter { !hidden.contains($0) }
        guard let first = visible.first, let last = visible.last else { return }
        state.setNavSelection(blocks: Set(visible), anchor: first, cursor: last)
    }

    private func outlineSelectionStep(from cursorIndex: Int, anchoredAt anchorIndex: Int, by delta: Int, blocks: [Block]) -> Int {
        guard !blocks.isEmpty else { return cursorIndex }
        // Subtree size for a block (number of descendants in preorder).
        func subtreeEnd(of blockID: BlockID, startingAt i: Int) -> Int {
            guard let block = document.find(blockID) else { return i + 1 }
            var size = 0
            countDescendants(block, into: &size)
            return i + 1 + size
        }

        if delta > 0 {
            if cursorIndex < anchorIndex {
                let end = subtreeEnd(of: blocks[cursorIndex].id, startingAt: cursorIndex)
                if end <= anchorIndex { return end }
                return min(anchorIndex, cursorIndex + 1)
            }
            let end = subtreeEnd(of: blocks[cursorIndex].id, startingAt: cursorIndex)
            if end > cursorIndex + 1 {
                guard end < blocks.count else { return cursorIndex }
                return end
            }
            return min(blocks.count - 1, cursorIndex + 1)
        }

        if delta < 0 {
            if cursorIndex > anchorIndex {
                let anchorEnd = subtreeEnd(of: blocks[anchorIndex].id, startingAt: anchorIndex)
                if (anchorIndex..<anchorEnd).contains(cursorIndex) {
                    return anchorIndex
                }
                return max(anchorIndex, cursorIndex - 1)
            }
            // Step up to the previous SIBLING (not just a previous preorder-
            // adjacent block, which might be a parent's last descendant).
            let cursorBlockID = blocks[cursorIndex].id
            let parentID = document.parent(of: cursorBlockID)
            let siblings: [Block] = parentID.flatMap(document.find)?.children ?? document.children
            if let posInParent = siblings.firstIndex(where: { $0.id == cursorBlockID }), posInParent > 0 {
                let prevSiblingID = siblings[posInParent - 1].id
                if let prevIdx = blocks.firstIndex(where: { $0.id == prevSiblingID }) {
                    return prevIdx
                }
            }
            return max(0, cursorIndex - 1)
        }

        return cursorIndex
    }

    private func countDescendants(_ block: Block, into out: inout Int) {
        for child in block.children {
            out += 1
            countDescendants(child, into: &out)
        }
    }

    private func effectiveSelectedIDs() -> Set<BlockID> {
        Set(effectiveSelectedIDsInDocumentOrder())
    }

    /// Selected blocks plus every descendant of each, in document order.
    /// Used by drag/copy/delete to expand a sparse selection into the full
    /// covered subtree.
    func effectiveSelectedIDsInDocumentOrder() -> [BlockID] {
        var out: [BlockID] = []
        var seen: Set<BlockID> = []
        for id in state.selection {
            guard let block = document.find(id) else { continue }
            collectPreorderIDs(block, into: &out, seen: &seen)
        }
        // Sort by document order.
        out.sort { (a, b) in
            (document.documentOrder(of: a) ?? .max) < (document.documentOrder(of: b) ?? .max)
        }
        if out.isEmpty, !state.selection.isEmpty {
            configuration.diagnostics.mode.error("effectiveSelectedIDs: state.selection has \(state.selection.count, privacy: .public) IDs but none present in document")
        }
        return out
    }

    func collectPreorderIDs(_ block: Block, into out: inout [BlockID], seen: inout Set<BlockID>) {
        if seen.insert(block.id).inserted {
            out.append(block.id)
        }
        for child in block.children {
            collectPreorderIDs(child, into: &out, seen: &seen)
        }
    }

    // MARK: - Selection-wide operations

    /// Move the contiguous selection up or down across outline siblings. Selected
    /// parents carry their descendants, so top-level blocks hop over whole sections.
    /// Tree analog: requires every selected subtree-root to share one parent;
    /// otherwise no-op.
    func moveSelectionInDocument(by delta: Int) {
        moveBlocksInDocument(state.selection, by: delta)
    }

    /// Same as `moveSelectionInDocument` but slides an explicit set of block IDs.
    /// The menu's Move Block Up/Down items use this with `{state.editingBlock}`
    /// when the active editor is in edit mode, since `state.selection` may not
    /// reflect the editing block.
    func moveBlocksInDocument(_ ids: Set<BlockID>, by delta: Int) {
        let roots = document.selectionSubtreeRoots(authoredIDs(ids))
        guard !roots.isEmpty,
              document.canSlideSiblings(
            Set(roots),
            by: delta,
            skippingHeadingIDs: state.collapsedHeadings
        )
        else { return }
        let prepared = preparedBlocksForTransfer(ids: roots)
        mutate("Move Block") {
            applyPreparedBlocks(prepared)
            _ = document.slideSiblings(
                Set(roots),
                by: delta,
                skippingHeadingIDs: state.collapsedHeadings
            )
        }
        configuration.diagnostics.navkey.debug("slideSiblings ids=\(ids.count, privacy: .public) roots=\(roots.count, privacy: .public) delta=\(delta, privacy: .public) moved=true")
    }

    func canMoveBlocksInDocument(_ ids: Set<BlockID>, by delta: Int) -> Bool {
        let roots = document.selectionSubtreeRoots(authoredIDs(ids))
        return !roots.isEmpty && document.canSlideSiblings(
            Set(roots),
            by: delta,
            skippingHeadingIDs: state.collapsedHeadings
        )
    }

    /// Delete every block in the current selection. No-op if the selection
    /// covers every top-level block.
    func deleteSelection() {
        deleteBlocks(ids: Array(state.selection), actionName: "Delete")
    }

    /// Swipe-delete on a heading is an exception to the usual rule: it removes
    /// only the heading row, lifting its body content to siblings. The post-
    /// mutation `enforceHeadingContainment()` re-folds those siblings into a
    /// preceding heading at the same scope if one exists.
    private func deleteHeadingKeepingChildren(_ id: BlockID) {
        guard let heading = document.find(id), heading.isHeading else { return }
        // Don't strand the document with no top-level blocks.
        if document.parent(of: id) == nil,
           document.children.count == 1,
           heading.children.isEmpty {
            return
        }

        let cursorTarget = nearestCursorAfterRemoval(of: [id])
        mutate("Delete") {
            document.removeBlockLiftingChildren(id)
        }
        if let target = cursorTarget { setCursor(target) }
    }

    private func deleteBlocks(ids: [BlockID], actionName: String) {
        let roots = document.selectionSubtreeRoots(authoredIDs(ids))
        guard !roots.isEmpty else { return }
        // Don't allow deleting the entire top-level tree.
        let coveredRoots = roots.filter { document.parent(of: $0) == nil }
        if coveredRoots.count >= document.children.count, document.children.count > 0 {
            return
        }

        // Sanity check: selection IDs all missing from the doc — would silently
        // no-op. Should be unreachable now that `Document.didReplaceChildren`
        // revalidates state on bulk-replace; log loudly if it ever fires again.
        if !roots.contains(where: { document.documentOrder(of: $0) != nil }) {
            configuration.diagnostics.mode.error("deleteBlocks: selection has no doc-present IDs roots=\(roots.count, privacy: .public)")
            return
        }

        let deletedDocumentLinks = documentLinks(inSubtreesRootedAt: roots)
        let cursorTarget = nearestCursorAfterRemoval(of: roots)
        mutate(actionName) {
            // Bottom-up by depth to avoid stranding a child whose parent was
            // already removed.
            let ordered = roots.sorted { (a, b) -> Bool in
                let da = (document.path(to: a)?.count ?? 0)
                let db = (document.path(to: b)?.count ?? 0)
                return da > db
            }
            for id in ordered {
                document.removeSubtree(id)
            }
        }

        if let id = cursorTarget {
            setCursor(id)
        }
        for link in deletedDocumentLinks {
            host.didDeleteDocumentLink(reference: link.reference, label: link.label, from: document)
        }
    }

    private func documentLinks(inSubtreesRootedAt roots: [BlockID]) -> [(reference: DocumentReference, label: String)] {
        var seen: Set<DocumentReference> = []
        var links: [(reference: DocumentReference, label: String)] = []

        func walk(_ block: Block) {
            if case .documentLink(let label, let reference) = block.kind,
               seen.insert(reference).inserted {
                links.append((reference: reference, label: String(label.characters)))
            }
            for child in block.children {
                walk(child)
            }
        }

        for id in roots {
            if let block = document.find(id) {
                walk(block)
            }
        }
        return links
    }

    /// Pick a cursor target after removing the given subtree-roots. Prefer
    /// the block that visually slides up to take the deleted area's place —
    /// the first non-deleted block AFTER the deleted range in preorder.
    /// Falls back to the last non-deleted block BEFORE the deleted range
    /// (when the deletion includes the document's tail).
    func nearestCursorAfterRemoval(of roots: [BlockID]) -> BlockID? {
        guard !roots.isEmpty else { return nil }
        var deleted: Set<BlockID> = []
        for id in roots {
            deleted.formUnion(document.subtreeIDs(of: id))
        }
        let orders = roots.compactMap { document.documentOrder(of: $0) }
        guard let minOrder = orders.min(), let maxOrder = orders.max() else { return nil }

        var lastBefore: BlockID?
        var firstAfter: BlockID?
        var index = 0
        document.walk { block, _, _ in
            let i = index
            index += 1
            if deleted.contains(block.id) { return }
            if i < minOrder {
                lastBefore = block.id
            } else if i > maxOrder, firstAfter == nil {
                firstAfter = block.id
            }
        }
        return firstAfter ?? lastBefore
    }

    /// Apply Tab / Shift-Tab indent change to the effective selection.
    func indentSelection(by delta: Int) {
        _ = indentBlocks(state.selection, by: delta)
    }

    /// Bulk indent/outdent. All-or-nothing: selected subtree-roots must form a
    /// contiguous sibling slab that can move together to one destination.
    @discardableResult
    func indentBlocks(_ ids: some Sequence<BlockID>, by delta: Int) -> Bool {
        let selected = authoredIDs(ids)
        guard let plan = indentPlan(ids: Array(selected), by: delta) else { return false }
        mutate(delta > 0 ? "Indent" : "Outdent") {
            if delta > 0 {
                document.indentSubtrees(plan.roots, to: plan.target)
            } else {
                document.outdentSubtrees(plan.roots, to: plan.target)
            }
        }
        revealHiddenBlocks(Set(plan.roots))
        return true
    }

    /// The ids that name the document's own blocks, leaving out region rows,
    /// which no edit reaches.
    func authoredIDs(_ ids: some Sequence<BlockID>) -> Set<BlockID> {
        Set(ids.lazy.filter { !document.isRegionBlock($0) })
    }

    func copySelectionToPasteboard() -> Bool {
        copyBlocksToPasteboard(ids: state.selection)
    }

    /// Cut: copy the selection to the pasteboard, then delete it as a single undo entry.
    /// Mirrors the `deleteSelection` guard against deleting the entire document.
    func cutSelectionToPasteboard() -> Bool {
        let roots = document.selectionSubtreeRoots(authoredIDs(state.selection))
        guard !roots.isEmpty else { return false }
        // Don't allow cutting every top-level block.
        let topLevelRoots = roots.filter { document.parent(of: $0) == nil }
        if topLevelRoots.count >= document.children.count, document.children.count > 0 {
            return false
        }
        guard copyBlocksToPasteboard(ids: roots) else { return false }

        let cursorTarget = nearestCursorAfterRemoval(of: roots)
        mutate("Cut") {
            let ordered = roots.sorted { (a, b) -> Bool in
                let da = (document.path(to: a)?.count ?? 0)
                let db = (document.path(to: b)?.count ?? 0)
                return da > db
            }
            for id in ordered {
                document.removeSubtree(id)
            }
        }

        if let id = cursorTarget {
            setCursor(id)
        } else {
            clearCursor()
        }
        return true
    }

    /// Paste: read a string from the pasteboard, hand it to the host to parse into
    /// blocks, and splice them in relative to the cursor block. See
    /// `spliceParsedBlocksAfter` for the placement rule and the identity
    /// guarantee applied to host-supplied blocks.
    func pasteFromPasteboard() -> Bool {
        // Image-on-pasteboard takes precedence over text — same rule as the
        // editor's `paste(_:)` override.
        #if os(macOS)
        let images = readPasteboardImages(NSPasteboard.general)
        #else
        let images = readPasteboardImages(UIPasteboard.general)
        #endif
        if !images.isEmpty {
            enqueueImageImport(images, after: state.cursor, focusLast: false)
            return true
        }

        let pasted: String
        let rich: PasteboardRichContent
        #if os(macOS)
        guard let str = NSPasteboard.general.string(forType: .string) else { return false }
        pasted = str
        rich = PasteboardRichContent(NSPasteboard.general)
        #else
        guard let str = UIPasteboard.general.string else { return false }
        pasted = str
        rich = PasteboardRichContent(UIPasteboard.general)
        #endif
        guard let parsed = parsePasteboard(pasted, rich: rich), !parsed.isEmpty else { return false }
        return spliceParsedBlocksAfter(state.cursor, parsed: parsed, focusLast: false)
    }

    /// Splice host-parsed blocks into the document after `anchorID` (or at the end
    /// of the document if `anchorID == nil` / not found). Placement: if the anchor
    /// has children and is not a collapsed section, the blocks become its first
    /// children; otherwise they become its next siblings. Depth is structural, so nothing is shifted — the
    /// subtrees land as the host handed them over. Returns true and either
    /// selects (`focusLast == false`, nav-mode) or enters edit mode on
    /// (`focusLast == true`, edit-mode paste) the last spliced block.
    ///
    /// Every incoming subtree is reminted. `BlockID` is editor identity scoped to
    /// one live `Document`, and a host parser is free to return whatever ids it
    /// likes — including ids already live in this document. Reminting at the
    /// receiving boundary closes that by construction rather than trusting the
    /// host. Hunch's parser happens to mint fresh ids already; a third-party host
    /// need not.
    @discardableResult
    func spliceParsedBlocksAfter(_ anchorID: BlockID?, parsed incoming: [Block], focusLast: Bool) -> Bool {
        guard !incoming.isEmpty else { return false }
        let parsed = incoming.map { $0.withFreshIDs() }

        // Tree analog of "after the anchor's section": if the anchor has
        // visible children, splice as the FIRST CHILDREN of the anchor;
        // otherwise (no children, or a collapsed toggle/heading whose
        // children are hidden) splice as the next siblings of the anchor
        // under its parent, after its hidden subtree.
        let dropPath: DropPath
        if let anchorID, !document.isRegionBlock(anchorID), let anchor = document.find(anchorID) {
            if !anchor.children.isEmpty, !isCollapsedSection(anchor) {
                dropPath = DropPath(parent: anchorID, position: 0)
            } else {
                let parentID = document.parent(of: anchorID)
                let siblings: [Block] = parentID.flatMap(document.find)?.children ?? document.children
                let i = siblings.firstIndex(where: { $0.id == anchorID }) ?? siblings.count - 1
                dropPath = DropPath(parent: parentID, position: i + 1)
            }
        } else {
            dropPath = DropPath(parent: nil, position: document.children.count)
        }

        mutate("Paste") {
            document.insertSubtrees(parsed, at: dropPath)
        }

        if let last = parsed.last {
            if focusLast {
                DispatchQueue.main.async { self.transferFocus(to: .editor(last.id, initialCursor: nil)) }
            } else {
                setCursor(last.id)
            }
        }
        return true
    }

    /// The host's reading of the richer forms wins when it offers one;
    /// otherwise the string.
    func parsePasteboard(_ string: String, rich: PasteboardRichContent) -> [Block]? {
        if !rich.isEmpty, let parsed = host.parseBlocksFromPasteboard(string, rich: rich) {
            return parsed
        }
        return host.parseBlocksFromPasteboard(string)
    }

    func copyBlocksToPasteboard(ids: some Sequence<BlockID>) -> Bool {
        let roots = document.selectionSubtreeRoots(Set(ids))
        guard !roots.isEmpty else { return false }
        let blocks = roots.compactMap { document.find($0) }
        let serialized = host.serializeBlocksForPasteboard(blocks)
        guard !serialized.isEmpty else { return false }
        let html = host.serializeBlocksForPasteboardHTML(blocks)

        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(serialized, forType: .string)
        if let html { pasteboard.setString(html, forType: .html) }
        #else
        var item: [String: Any] = [UTType.utf8PlainText.identifier: serialized]
        if let html { item[UTType.html.identifier] = html }
        UIPasteboard.general.setItems([item])
        #endif
        return true
    }

    // MARK: - Editor-side keyboard handling (delegated from the active BlockTextEditor)

    private func handleEditorKey(_ key: BlockKey, blockID: BlockID) -> KeyPress.Result {
        // Sync live text into the binding before dispatching. Structural ops
        // (splitBlock, deleteEmptyBlock, changeIndent, convertBlockToDocument,
        // …) all read `block.text` from the model *before* invoking
        // `mutate(...)` and `mutate`'s own `flushActiveText` would fire
        // too late — the read would have already used the stale binding.
        // Idempotent (`textStorageDirty == false` short-circuits), so the
        // mention/escape cases that don't actually need a commit pay nothing.
        undoController.flushActiveText?()
        switch key {
        case .enter(let selectionStart, let selectionEnd):
            return splitBlock(blockID, selectionStart: selectionStart, selectionEnd: selectionEnd)
        case .backspaceAtStart:
            return deleteEmptyBlock(blockID)
        case .tab:
            return changeIndent(blockID, by: +1)
        case .shiftTab:
            return changeIndent(blockID, by: -1)
        case .escape:
            transferFocus(to: .nav(cursor: state.editingBlock))
            return .handled
        case .cmdK(let preferredTitle):
            return convertBlockToDocument(blockID: blockID, preferredTitle: preferredTitle)
        case .showBlockMenu:
            // Leave the text (committing it) and open the menu on the next
            // tick, after the session-state change has cleared any old one.
            handleHandleClick(blockID: blockID)
            return .handled
        case .navigateBack:
            host.navigateBack()
            return .handled
        case .exitEditUp:
            transferFocus(to: .nav(cursor: state.editingBlock))
            DispatchQueue.main.async { moveCursor(by: -1) }
            return .handled
        case .exitEditDown:
            transferFocus(to: .nav(cursor: state.editingBlock))
            DispatchQueue.main.async { moveCursor(by: +1) }
            return .handled
        case .exitEditLeft:
            return exitEditHorizontal(blockID, by: -1)
        case .exitEditRight:
            return exitEditHorizontal(blockID, by: +1)
        case .completionUp:
            return moveCompletionSelection(by: -1)
        case .completionDown:
            return moveCompletionSelection(by: +1)
        case .completionCommit:
            return commitCompletionSelection()
        case .completionDismiss:
            state.closeCompletionMenu()
            return .handled
        case .paste(let str, let rich):
            return handleEditorPaste(str, rich: rich, blockID: blockID)
        case .imagesPasted(let images):
            return handleEditorImagePaste(images, blockID: blockID)
        }
    }

    /// Queue pasted image bytes for durable, document-scoped host storage, then
    /// insert all returned sources in one transaction. The paste is handled
    /// immediately so the platform text view never inserts a string fallback.
    private func handleEditorImagePaste(_ images: [PastedImage], blockID: BlockID) -> KeyPress.Result {
        guard !images.isEmpty else { return .handled }
        enqueueImageImport(images, after: blockID, focusLast: false)
        return .handled
    }

    private func enqueueImageImport(
        _ images: [PastedImage],
        after originalAnchor: BlockID?,
        focusLast: Bool
    ) {
        let host = host
        let document = document
        let state = state
        state.enqueueImageImport { @MainActor in
            let sources = await host.saveImages(images, in: document)
            guard !Task.isCancelled, !sources.isEmpty else { return }
            let blocks = sources.map { Block.image(source: $0, alt: "") }
            let anchor = state.imageImportAnchor(after: originalAnchor, in: document)
            guard spliceParsedBlocksAfter(anchor, parsed: blocks, focusLast: focusLast),
                  let last = state.cursor else { return }
            state.recordImageImport(last, after: originalAnchor)
        }
    }

    /// Decide what to do with a paste arriving from the active row's editor:
    /// - If parsing fails or returns empty, return `.ignored` so the platform
    ///   text view does its native paste of the raw string.
    /// - If parsing returns exactly one `.paragraph`, also return `.ignored`:
    ///   native paste preserves cursor position + typing-undo coalescing for
    ///   plain inline text. (Inline-mark interpretation of single-paragraph
    ///   markdown is a known follow-up.)
    /// - Otherwise (≥2 blocks, or a single non-paragraph block like `- foo`),
    ///   splice the parsed blocks immediately below the row's section and
    ///   move focus to the last one.
    private func handleEditorPaste(_ str: String, rich: PasteboardRichContent, blockID: BlockID) -> KeyPress.Result {
        guard let parsed = parsePasteboard(str, rich: rich), !parsed.isEmpty else {
            return .ignored
        }
        if parsed.count == 1, case .paragraph = parsed[0].kind {
            return .ignored
        }
        spliceParsedBlocksAfter(blockID, parsed: parsed, focusLast: true)
        return .handled
    }


    /// Internal rather than private so `BlockIdentityLifecycleTests` can assert
    /// the split row of the BlockID lifecycle contract directly: the original id
    /// stays with the leading row and the trailing row gets a fresh one.
    func splitBlock(_ blockID: BlockID, selectionStart: Int, selectionEnd: Int) -> KeyPress.Result {
        guard let block = document.find(blockID) else { return .ignored }
        let attr = block.text
        let total = attr.characters.count
        // Return over a selection deletes the selected range as part of the split:
        // head ends at the selection's start, tail begins after its end. Empty
        // selection collapses to the standard cursor split. Slice on the
        // AttributedString directly so bold/italic/code/strike/link survive — a
        // round-trip through `String(attr.characters)` would strip every mark.
        let safeStart = max(0, min(selectionStart, total))
        let safeEnd = max(safeStart, min(selectionEnd, total))
        let startIdx = attr.index(attr.startIndex, offsetByCharacters: safeStart)
        let endIdx = attr.index(attr.startIndex, offsetByCharacters: safeEnd)
        let headAttr = AttributedString(attr[attr.startIndex..<startIdx])
        let tailAttr = AttributedString(attr[endIdx..<attr.endIndex])
        let headEmpty = headAttr.characters.isEmpty
        let tailEmpty = tailAttr.characters.isEmpty

        // Enter-triggered autotransforms (`---`, ` ``` `) only fire when the cursor is at
        // the end of the row (tail empty) and the head matches a whole-row trigger.
        if tailEmpty,
           let result = detectEnterAutotransform(text: headAttr) {
            applyAutotransform(result.transform, remainingText: result.remainingText, blockID: blockID)
            return .handled
        }

        // Empty + indented row: Return tries to outdent. If the outdent is
        // refused (e.g. parent is a heading — heading-containment forbids
        // outdent there), fall through to the convert-to-paragraph or split
        // path so the user gets SOMETHING useful instead of a no-op.
        if headEmpty, tailEmpty, document.parent(of: blockID) != nil {
            let result = changeIndent(blockID, by: -1)
            if result == .handled { return result }
        }

        // Return at the START of a parent block with children: keep the head
        // row (and its sub-bullets) intact and insert a fresh empty sibling
        // of the same kind ABOVE it. Without this, the default split below
        // would wipe the head text and reattach it as a sibling AFTER the
        // children, orphaning the sub-bullets under an empty row.
        if headEmpty, !tailEmpty, !block.children.isEmpty {
            let newBlock = followUpBlock(after: block, withText: AttributedString())
            let parentID = document.parent(of: blockID)
            let siblings: [Block] = parentID.flatMap(document.find)?.children ?? document.children
            let i = siblings.firstIndex(where: { $0.id == blockID }) ?? siblings.count
            mutate("Split Block") {
                document.insertSubtree(newBlock, at: DropPath(parent: parentID, position: i))
            }
            transferFocus(to: .editor(newBlock.id, initialCursor: .offset(0)))
            return .handled
        }

        // Enter at end of a block that has children: add a child instead of a
        // sibling between the parent and its first child. Two flavors:
        //   * Closed toggle — children are hidden, so insert a
        //     sibling AFTER the whole collapsed section instead.
        //   * Anything else with children — insert a new FIRST child of the
        //     same kind as the existing first child.
        if tailEmpty, !block.children.isEmpty {
            if isCollapsedSection(block) {
                let parentID = document.parent(of: blockID)
                let siblings: [Block] = parentID.flatMap(document.find)?.children ?? document.children
                let i = siblings.firstIndex(where: { $0.id == blockID }) ?? siblings.count - 1
                let newBlock = followUpBlock(after: block, withText: AttributedString())
                mutate("Split Block") {
                    document.insertSubtree(newBlock, at: DropPath(parent: parentID, position: i + 1))
                }
                transferFocus(to: .editor(newBlock.id, initialCursor: .offset(0)))
                return .handled
            } else {
                let firstChild = block.children[0]
                let newBlock = followUpBlock(after: firstChild, withText: AttributedString())
                mutate("Split Block") {
                    document.insertSubtree(newBlock, at: DropPath(parent: blockID, position: 0))
                }
                transferFocus(to: .editor(newBlock.id, initialCursor: .offset(0)))
                return .handled
            }
        }

        // Empty list item + Enter exits the list: convert to paragraph in place.
        // Reached only when the block has no children (handled above) and the
        // row is fully empty.
        if headEmpty && tailEmpty {
            switch block.kind {
            case .bullet, .numbered, .todo:
                mutate("Convert to Paragraph") {
                    document.mutate(blockID) { existing in
                        existing.kind = .paragraph(text: AttributedString())
                    }
                }
                return .handled
            default:
                break
            }
        }

        let newBlock = followUpBlock(after: block, withText: tailAttr)
        let parentID = document.parent(of: blockID)
        let siblings: [Block] = parentID.flatMap(document.find)?.children ?? document.children
        let i = siblings.firstIndex(where: { $0.id == blockID }) ?? siblings.count - 1

        mutate("Split Block") {
            document.setText(blockID, headAttr)
            document.insertSubtree(newBlock, at: DropPath(parent: parentID, position: i + 1))
        }
        transferFocus(to: .editor(newBlock.id, initialCursor: .offset(0)))
        return .handled
    }

    func navigateIntoDocumentLink(_ blockID: BlockID, at target: DocumentOpenTarget = .current) -> Bool {
        guard let block = document.find(blockID),
              case .documentLink(_, let path) = block.kind else {
            return false
        }
        // Silently swallow the action when the target can't be opened —
        // gone, unreachable, or not resolved yet. The row already shows what
        // it knows; navigating would wedge the nav stack on a load that is
        // going to fail. Swallowed rather than ignored so the keypress doesn't
        // fall through to something else.
        guard host.lookupDocument(path).can(.navigate) else { return true }
        transferFocus(to: .nav(cursor: blockID))
        Self.open(path, at: target, host: host)
        return true
    }


    /// Reshape the block whose row's editor just fired an autotransform. The
    /// transform's `apply(to:)` returns the new block(s). Single-block transforms
    /// (heading/bullet/numbered/todo/quote/toggle) mutate `kind` in place so the
    /// BlockID and children survive — a fresh ID would make the post-transaction
    /// `revalidate` snap the selection (and viewport) to the top of the document.
    /// Multi-block transforms (divider/codeFence) splice via `replaceSubtree` and
    /// refocus on `transform.focusReplacementIndex` (the trailing fresh paragraph).
    func applyAutotransform(_ transform: BlockTransform, remainingText: AttributedString, blockID: BlockID) {
        guard let block = document.find(blockID) else { return }
        if case let .callout(trigger) = transform {
            // Only a paragraph becomes a callout by typing; the callout keeps the block's id.
            guard case .paragraph = block.kind,
                  let callout = editorCallouts.first(where: { $0.trigger == trigger }) else { return }
            var source = block
            source.kind = .paragraph(text: remainingText)
            guard let replacement = callout.turnInto(source), replacement.id == blockID else { return }
            mutate("Format Block", persistenceDelay: typingCheckpointDelay) {
                document.replaceSubtree(blockID, with: [replacement])
            }
            DispatchQueue.main.async { transferFocus(to: .editor(blockID, initialCursor: nil)) }
            return
        }
        let replacements = transform.apply(to: remainingText)
        guard !replacements.isEmpty else { return }

        let focusID: BlockID
        let focusKind: BlockKind
        if replacements.count == 1, let replacement = replacements.first {
            // Single-block transforms (heading/bullet/numbered/todo/quote/toggle):
            // mutate `kind` in place so the BlockID — and any children (the
            // toggle case) — survive. A fresh ID would make the post-transaction
            // `revalidate` think the editing block vanished and snap the
            // selection (and the viewport) to the top of the document.
            mutate("Format Block", persistenceDelay: typingCheckpointDelay) {
                document.mutate(blockID) { $0.kind = replacement.kind }
            }
            focusID = blockID
            focusKind = replacement.kind
        } else {
            // divider / codeFence produce two blocks (transform + fresh
            // paragraph for the cursor); splice the subtree as before.
            mutate("Format Block", persistenceDelay: typingCheckpointDelay) {
                document.replaceSubtree(blockID, with: replacements)
            }
            let focusTarget = replacements[transform.focusReplacementIndex]
            focusID = focusTarget.id
            focusKind = focusTarget.kind
        }
        DispatchQueue.main.async {
            switch focusKind {
            case .code, .divider, .documentLink:
                transferFocus(to: .nav(cursor: focusID))
            default:
                transferFocus(to: .editor(focusID, initialCursor: nil))
            }
        }
    }

    /// Nav-mode Cmd+Return: create an empty paragraph sibling directly
    /// after the selected block and keep the original selected in navigation mode.
    func createEmptySiblingAndSelect() -> Bool {
        guard let id = state.cursor, state.selection.count == 1 else { return false }
        return insertEmptySiblingAfter(id)
    }

    func insertEmptySiblingAfter(_ id: BlockID) -> Bool {
        guard document.find(id) != nil, !document.isRegionBlock(id) else { return false }
        let newBlock = Block.paragraph(text: AttributedString())
        // Insert as the next sibling — even containers with children
        // (toggles, lists) get a peer below, not a nested first-child.
        // Headings auto-refold their body via enforceHeadingContainment(), so
        // a sibling inserted after a heading lands at the end of its section.
        let dropPath = emptySiblingDropPath(after: id)

        mutate("New Block") {
            document.insertSubtree(newBlock, at: dropPath)
        }
        transferFocus(to: .nav(cursor: id))
        return true
    }

    /// Where Cmd+Return's new paragraph goes: right after `id`, at the indent
    /// of the line that follows it. When `id` is the last child of a list item,
    /// toggle or quote, the next line is shallower, so the paragraph climbs
    /// out to sit just after that ancestor instead of staying nested. It never
    /// climbs out of a heading's section or a read-only region, and at the end
    /// of the document (no following line) it stays a plain sibling of `id`.
    func emptySiblingDropPath(after id: BlockID) -> DropPath {
        func siblings(under parentID: BlockID?) -> [Block] {
            parentID.flatMap(document.find)?.children ?? document.children
        }
        func dropPath(after anchor: BlockID) -> DropPath {
            let parentID = document.parent(of: anchor)
            let list = siblings(under: parentID)
            let i = list.firstIndex(where: { $0.id == anchor }) ?? list.count - 1
            return DropPath(parent: parentID, position: i + 1)
        }

        var anchor = id
        while true {
            let parentID = document.parent(of: anchor)
            if siblings(under: parentID).last?.id != anchor { return dropPath(after: anchor) }
            // End of the document: no following line to match.
            guard let parentID, let parent = document.find(parentID) else { return dropPath(after: id) }
            // A heading's body isn't drawn indented, and a read-only region
            // can't take the new row, so stop climbing at either.
            if case .heading = parent.kind { return dropPath(after: anchor) }
            if document.isRegionBlock(parentID) { return dropPath(after: anchor) }
            anchor = parentID
        }
    }

    private func followUpBlock(after block: Block, withText text: AttributedString) -> Block {
        switch block.kind {
        case .bullet:
            return .bullet(text: text)
        case .numbered:
            return .numbered(text: text)
        case .todo:
            return .todo(text: text, done: false)
        case .heading, .paragraph, .quote, .toggle, .code, .divider, .documentLink, .image, .unsupported:
            return .paragraph(text: text)
        }
    }

    /// Handle backspace pressed with the cursor at offset 0 of a block. Three shapes:
    /// 1. Non-paragraph (bullet/numbered/todo/heading/quote/toggle) with any text →
    ///    convert to a paragraph at the same indent, preserving the text. Cursor
    ///    stays at offset 0 of the same row.
    /// 2. Empty paragraph → delete the row and focus the previous block (cursor at
    ///    end). No-op if there's nothing to focus.
    /// 3. Non-empty paragraph → merge its text into the previous text-bearing block
    ///    (paragraph/heading/bullet/numbered/todo/quote/toggle). Cursor lands at the
    ///    join point. If the previous block isn't text-bearing (code/divider/documentLink)
    ///    we ignore — the user can navigate up and delete it
    ///    explicitly.
    /// Internal rather than private for the same reason as `splitBlock`: the
    /// merge row of the BlockID lifecycle contract (survivor keeps its id, the
    /// removed row's id dies) is asserted directly.
    func deleteEmptyBlock(_ blockID: BlockID) -> KeyPress.Result {
        guard let block = document.find(blockID) else { return .ignored }
        // The host's content goes with the title, so the title stays one.
        if contentBelow(blockID) != nil { return .handled }

        // Empty + nested row: backspace tries to outdent. If outdent is
        // refused (parent is a heading — heading-containment forbids it),
        // fall through to the convert-to-paragraph or merge path.
        if document.parent(of: blockID) != nil, String(block.text.characters).isEmpty {
            let result = changeIndent(blockID, by: -1)
            if result == .handled { return result }
        }

        let isParagraph: Bool = {
            if case .paragraph = block.kind { return true }
            return false
        }()

        if !isParagraph {
            // Convert to paragraph in place, preserving any text. The cursor stays at
            // offset 0 — if the editor re-mounts because the row layout changed, the
            // pending-cursor channel steers it back to 0 instead of seek-to-end.
            switch block.kind {
            case .bullet, .numbered, .todo, .heading, .quote, .toggle:
                let preservedText = block.text
                state.setPendingInitialCursor(.offset(0))
                mutate("Convert to Paragraph") {
                    document.mutate(blockID) { existing in
                        existing.kind = .paragraph(text: preservedText)
                    }
                }
                return .handled
            default:
                return .ignored
            }
        }

        let plain = String(block.text.characters)
        let previousID = document.preorderPredecessor(of: blockID)

        if plain.isEmpty {
            // Don't allow deleting the last top-level block.
            if document.children.count <= 1, document.parent(of: blockID) == nil {
                return .ignored
            }
            mutate("Delete Block") {
                document.removeSubtree(blockID)
            }
            if let previousID {
                transferFocus(to: .editor(previousID, initialCursor: nil))
            }
            return .handled
        }

        // Non-empty paragraph: merge into the previous text-bearing block.
        guard let previousID, let previous = document.find(previousID) else { return .ignored }
        // Nor does it take in the text on the other side of that content.
        if contentBelow(previousID) != nil { return .handled }
        switch previous.kind {
        case .paragraph, .heading, .bullet, .numbered, .todo, .quote, .toggle:
            break
        case .code, .divider, .documentLink, .image, .unsupported:
            return .ignored
        }
        let previousLen = previous.text.characters.count
        var combined = previous.text
        combined.append(block.text)

        mutate("Merge Block") {
            document.setText(previousID, combined)
            document.removeSubtree(blockID)
        }
        transferFocus(to: .editor(previousID, initialCursor: .offset(previousLen)))
        return .handled
    }

    func changeIndent(_ blockID: BlockID, by delta: Int) -> KeyPress.Result {
        // Tree analog of indent/outdent: reparent to the previous sibling
        // (delta = +1) or to the next sibling of the parent (delta = -1).
        if delta > 0 {
            guard document.canIndent(blockID) else { return .ignored }
            mutate("Indent") {
                document.indent(blockID)
            }
        } else if delta < 0 {
            guard document.canOutdent(blockID) else { return .ignored }
            mutate("Outdent") {
                document.outdent(blockID)
            }
        } else {
            return .ignored
        }
        revealHiddenBlocks([blockID])
        return .handled
    }

    private struct IndentPlan {
        let roots: [BlockID]
        let target: DropPath
    }

    /// Resolve Tab / Shift-Tab for a single selected subtree or a contiguous
    /// sibling slab. Mixed-parent and non-contiguous selections are rejected
    /// rather than partially moved.
    private func indentPlan(ids: [BlockID], by delta: Int) -> IndentPlan? {
        let roots = document.selectionSubtreeRoots(Set(ids))
        guard !roots.isEmpty, delta != 0 else { return nil }

        let parentID = document.parent(of: roots[0])
        guard roots.allSatisfy({ document.parent(of: $0) == parentID }) else { return nil }

        let siblings: [Block] = parentID.flatMap(document.find)?.children ?? document.children
        let positions = roots.compactMap { id in siblings.firstIndex { $0.id == id } }.sorted()
        guard positions.count == roots.count,
              let first = positions.first,
              let last = positions.last,
              positions == Array(first...last)
        else { return nil }

        let target: DropPath
        if delta > 0 {
            guard first > 0 else { return nil }
            let previousSibling = siblings[first - 1]
            target = DropPath(parent: previousSibling.id, position: previousSibling.children.count)
        } else {
            guard let parentID,
                  let parentBlock = document.find(parentID),
                  !parentBlock.isHeading
            else { return nil }

            let grandparentID = document.parent(of: parentID)
            let outerSiblings: [Block] = grandparentID.flatMap(document.find)?.children ?? document.children
            guard let parentIndex = outerSiblings.firstIndex(where: { $0.id == parentID }) else { return nil }
            target = DropPath(parent: grandparentID, position: parentIndex + 1)
        }

        // Outdenting a heading out of a list item may land it in a heading
        // body it can't belong to; heading containment lifts it out.
        guard document.canDrop(ids: roots, to: target, liftingHeadings: delta < 0) else { return nil }
        return IndentPlan(roots: roots, target: target)
    }

    /// Multi-block indent/outdent validity. Mirrors `indentBlocks` exactly so
    /// menu enablement and keyboard execution agree.
    func canChangeIndent(ids: [BlockID], by delta: Int) -> Bool {
        indentPlan(ids: ids, by: delta) != nil
    }
}

public extension EditorView {
    /// Draw `content` between the page's title and its first block. It is the host's, and no part of
    /// the document: the caret, selection, drags and undo pass over it. A page with no title has none,
    /// so Backspace neither makes the title a paragraph nor joins the first one to it.
    /// A page that has it doesn't open with a caret when it holds only its title.
    func belowTitle<Content: View>(@ViewBuilder _ content: () -> Content) -> Self {
        var copy = self
        copy.belowTitle = AnyView(content())
        return copy
    }

    /// The host's content that goes below this block, if it is the page's title.
    internal func contentBelow(_ id: BlockID) -> AnyView? { isPageTitleID(id) ? belowTitle : nil }
}
