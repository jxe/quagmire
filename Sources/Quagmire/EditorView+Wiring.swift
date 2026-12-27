import SwiftUI
#if os(macOS)
import AppKit
#endif

// MARK: - Command and undo wiring
//
// EditorView holds two `@State`-owned reference types — `editorCommands`
// (an `EditorCommands` whose `perform` / `can` closures the menu and
// keyboard handlers call) and `undoController` (a `DocumentUndoController`
// that owns the shared `UndoManager`). Both are installed once on first appear.
//
// The hooks `installUndoApply` wires onto `Document` (preMutation,
// didCommitTransaction, didReplaceChildren) capture the View struct by value,
// so they capture the underlying `Document` and `EditorState` references.
// Reads happen at fire time, so a captured-state closure that runs after the
// user has edited still sees fresh model state.
//
// Wiring lives in this file so `EditorView.swift` doesn't carry a
// 100-line setter assignment block in `onAppear`.

extension EditorView {
    /// Read-only pages keep presentation actions without exposing any command
    /// that can mutate authored blocks or enter text editing.
    func wireReadOnlyCommands() {
        editorCommands.focusNavigation = { forcePageFocusGrab() }
        editorCommands.perform = { action in
            switch action {
            case .findInPage: presentFind()
            case .foldAllHeadings: foldAllHeadings()
            case .unfoldAllHeadings: unfoldAllHeadings()
            case .navigateBack: host.navigateBack()
            default: break
            }
        }
        editorCommands.can = { predicate in
            switch predicate {
            case .canFoldAllHeadings: canFoldAllHeadings
            case .canUnfoldAllHeadings: canUnfoldAllHeadings
            default: false
            }
        }
        editorCommands.performBlockAction = { _ in }
        editorCommands.canPerformBlockAction = { _ in false }
        editorCommands.activeEditingBlock = { nil }
        editorCommands.insertText = { _, _ in false }
        editorCommands.previewText = { _, _ in false }
        editorCommands.moveDraggedBlocks = { _, _ in }
    }

    /// Install `editorCommands.perform` / `editorCommands.can`. Called once
    /// from `onAppear`. Each `EditorAction` arm dispatches to a private
    /// helper on `EditorView` (kept there so they read the View's state
    /// directly without an extra parameter pass).
    func wireEditorCommands() {
        editorCommands.focusNavigation = {
            if let editingBlock = state.editingBlock {
                transferFocus(to: .nav(cursor: editingBlock))
            }
            forcePageFocusGrab()
        }
        editorCommands.perform = { action in
#if os(macOS)
            guard !foreignTextInputHasFocus || action == .escape else { return }
#endif
            switch action {
            case .openBlockActionMenu:
                guard let id = topSelectedBlockID() else { return }
                if state.editingBlock != nil {
                    handleHandleClick(blockID: id)
                } else {
                    actionSheet = BlockActionSheet(id: id)
                }

            case .openMoveTo:
                guard let id = topSelectedBlockID() else { return }
                let targetIDs = menuTargetIDs(anchorID: id)
                if targetIDs.contains(where: document.isRegionBlock) {
                    if let references = relocatableRegionLinks(targetIDs) { relocateRegionLinks(references) }
                    return
                }
                guard host.supportsMoveDestinationPicker else { return }
                let inDoc = inDocMoveCandidates(excluding: targetIDs)
                Task { @MainActor in
                    let destination = await host.moveDestination(for: targetIDs, candidates: inDoc)
                    switch destination {
                    case .document(let reference):
                        await moveBlocks(ids: targetIDs, intoDocument: reference)
                    case .block(let parentID):
                        moveBlocks(ids: targetIDs, asChildrenOf: parentID, snapshot: [], hidden: [])
                    case nil:
                        break
                    }
                }

            case .toggleLinkOrDocument:
                guard host.supportsDocumentCreation else { return }
                guard let id = state.cursor, state.selection.count == 1 else { return }
                // The Cmd-K menu shortcut wins over NSTextView's keyDown, so the
                // live-text capture path in BlockTextEditor's keyDown never runs.
                // Mirror it here: capture the selected substring (or full string)
                // directly from the live text view, so a freshly-typed row whose
                // binding is still empty still gets its typed text used as the
                // new page's title. The commit itself happens centrally in
                // `mutate(...)` inside `convertBlockToDocument`.
                var preferred: String? = nil
                #if os(macOS)
                if let view = activeContainedTextView() {
                    let range = view.selectedRange()
                    let str = view.string
                    if range.length > 0, let r = Range(range, in: str) {
                        preferred = String(str[r])
                    } else if !str.isEmpty {
                        preferred = str
                    }
                }
                #endif
                _ = convertBlockToDocument(blockID: id, preferredTitle: preferred)

            case .toggleInlineMark(let mark):
                #if os(macOS)
                if let view = activeContainedTextView() {
                    view.toggleInlineMark(mark)
                    return
                }
                #endif
                switch mark {
                case .bold: _ = toggleBoldOnSelection()
                case .italic: _ = toggleItalicOnSelection()
                case .strikethrough: _ = toggleStrikethroughOnSelection()
                case .code: break
                }

            case .indent:
                runDualMode(
                    edit: { bid in _ = changeIndent(bid, by: +1) },
                    nav: { indentSelection(by: 1) }
                )
            case .outdent:
                runDualMode(
                    edit: { bid in _ = changeIndent(bid, by: -1) },
                    nav: { indentSelection(by: -1) }
                )
            case .newBlockBelow:
                runDualMode(
                    edit: { bid in _ = insertEmptySiblingAfter(bid) },
                    nav: { _ = createEmptySiblingAndSelect() }
                )
            case .moveBlockUp:
                runDualMode(
                    edit: { bid in moveBlocksInDocument(Set([bid]), by: -1) },
                    nav: { moveSelectionInDocument(by: -1) }
                )
            case .moveBlockDown:
                runDualMode(
                    edit: { bid in moveBlocksInDocument(Set([bid]), by: +1) },
                    nav: { moveSelectionInDocument(by: +1) }
                )
            case .foldAllHeadings:
                foldAllHeadings()
            case .unfoldAllHeadings:
                unfoldAllHeadings()
            case .findInPage:
                presentFind()
            case .filterThroughCommand:
                presentFilterCommand()

            // Nav-mode keyboard actions. Fired from `handleNavKeyPress` via
            // the binding table below; not exposed in the menu bar (the
            // system equivalents handle those there).
            case .copySelection:
                _ = copySelectionToPasteboard()
            case .pasteFromPasteboard:
                _ = pasteFromPasteboard()
            case .cutSelection:
                _ = cutSelectionToPasteboard()
            case .deleteSelection:
                deleteSelection()
            case .escape:
                handleEscapeKey()
            case .selectAll:
                selectAllBlocks()
            case .navigateBack:
                host.navigateBack()
            case .moveCursor(let delta):
                moveCursor(by: delta)
            case .extendSelection(let delta):
                extendSelection(by: delta)
            case .enterEditOrOpenDocument:
                if let id = state.cursor, state.selection.count == 1 {
                    if navigateIntoDocumentLink(id) { return }
                    transferFocus(to: .editor(id, initialCursor: nil))
                }
            case .navRightArrow:
                _ = handleNavRightArrow()
            case .navLeftArrow:
                _ = handleNavLeftArrow()
            }
        }

        editorCommands.can = { predicate in
#if os(macOS)
            guard !foreignTextInputHasFocus else { return false }
#endif
            switch predicate {
            case .canIndent:
                if let bid = state.editingBlock {
                    return document.canIndent(bid)
                }
                let roots = document.selectionSubtreeRoots(state.selection)
                return !roots.isEmpty && roots.allSatisfy { document.canIndent($0) }
            case .canOutdent:
                if let bid = state.editingBlock {
                    return document.canOutdent(bid)
                }
                let roots = document.selectionSubtreeRoots(state.selection)
                return !roots.isEmpty && roots.allSatisfy { document.canOutdent($0) }
            case .canMoveBlockUp:
                return canMoveBlocksInDocument(
                    state.editingBlock.map { Set([$0]) } ?? state.selection,
                    by: -1
                )
            case .canMoveBlockDown:
                return canMoveBlocksInDocument(
                    state.editingBlock.map { Set([$0]) } ?? state.selection,
                    by: 1
                )
            case .canFoldAllHeadings:
                return canFoldAllHeadings
            case .canUnfoldAllHeadings:
                return canUnfoldAllHeadings
            case .canFilterThroughCommand:
                return canFilterThroughCommand
            }
        }

        editorCommands.performBlockAction = { actionID in
            performBlockAction(id: actionID)
        }
        editorCommands.canPerformBlockAction = { actionID in
            guard runningBlockActionID == nil else { return false }
            let context = selectedBlockActionContext()
            return host.blockActions(in: document).contains { action in
                action.id == actionID && action.isApplicable(to: context)
            }
        }

        editorCommands.activeEditingBlock = {
            guard let block = state.editingBlock else { return nil }
            // Remember the caret too: by the time a transcript arrives, the
            // click that stopped the recording may have ended editing.
            undoController.externalInsertionAnchor = undoController.activeEditorCaretOffset?()
                .map { (block: block, offset: $0) }
            return block
        }
        editorCommands.insertText = { text, target in
            insertExternalText(text, into: target)
        }
        editorCommands.previewText = { text, target in
            guard !readOnly, state.editingBlock == target else { return false }
            return undoController.previewTextInActiveEditor?(DictatedItems.preview(text)) == true
        }
        editorCommands.moveDraggedBlocks = { ids, destination in
            Task { @MainActor in
                await moveBlocks(ids: ids, intoDocument: destination)
            }
        }
    }

    /// Deliver delayed external text to the block captured when the operation
    /// began. Prefer the mounted native editor so insertion uses its live caret;
    /// if focus moved meanwhile, keep the captured block and insert where its
    /// caret was then (see `activeEditingBlock`), or append without one.
    func insertExternalText(_ rawText: String, into target: BlockID) -> Bool {
        guard !readOnly else { return false }
        // Spoken list commands: the first item goes in at the caret and the
        // rest become list items after the block.
        let items = DictatedItems.split(rawText)
        DictationHint.noteRecording(usedCommands: items.count > 1)
        if items.count > 1 {
            guard insertExternalPlainText(items[0].text, into: target) else { return false }
            insertDictatedItems(Array(items.dropFirst()), after: target)
            return true
        }
        return insertExternalPlainText(items.first?.text ?? rawText, into: target)
    }

    /// Items after the first of a dictation inserted at `target`'s caret,
    /// as list items following it. Levels count from the target, so items
    /// one level in become its children when it can hold them.
    private func insertDictatedItems(_ items: [DictatedItems.Item], after target: BlockID) {
        guard let block = document.find(target), let path = document.path(to: target),
              let index = path.last else { return }
        // The first item is the target itself: give the rest a level-0 anchor.
        let anchored = [DictatedItems.Item(level: 0, text: "-")] + items.map {
            DictatedItems.Item(level: $0.level, text: $0.text)
        }
        // A fresh block of the target's list kind: the target's own id and
        // children must not travel into the new items.
        let listKind: Block
        switch block.kind {
        case .numbered: listKind = .numbered(text: AttributedString())
        case .todo: listKind = .todo(text: AttributedString(), done: false)
        default: listKind = .bullet(text: AttributedString())
        }
        let blocks = DictatedItems.blocks(for: anchored, replacing: listKind)
        let children = blocks[0].children
        let followers = Array(blocks.dropFirst())
        let parent = document.parent(of: target)
        mutate("Insert Dictation") {
            if !children.isEmpty {
                if block.isContainer {
                    document.insertSubtrees(children, at: DropPath(parent: target, position: block.children.count))
                } else {
                    document.insertSubtrees(children, at: DropPath(parent: parent, position: index + 1))
                }
            }
            if !followers.isEmpty {
                let position = (document.path(to: target)?.last ?? index) + 1
                    + (block.isContainer ? 0 : children.count)
                document.insertSubtrees(followers, at: DropPath(parent: parent, position: position))
            }
        }
    }

    private func insertExternalPlainText(_ rawText: String, into target: BlockID) -> Bool {
        guard !readOnly else { return false }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let block = document.find(target) else { return false }

        if state.editingBlock == target {
            undoController.breakCoalescing()
            if undoController.insertTextIntoActiveEditor?(text) == true {
                undoController.breakCoalescing()
                undoController.externalInsertionAnchor = nil
                return true
            }
        }

        // The live editor has gone: put the text where the caret was when
        // the operation began, or at the end of the block.
        let characters = block.text.characters
        let anchor = undoController.externalInsertionAnchor
        let offset = anchor.flatMap { $0.block == target ? min(max($0.offset, 0), characters.count) : nil }
            ?? characters.count
        let index = characters.index(characters.startIndex, offsetBy: offset)
        let existing = String(characters)
        let insertion = inlineDictationInsertion(
            text,
            in: existing,
            replacing: NSRange(location: String(characters[..<index]).utf16.count, length: 0)
        )
        mutate("Insert Dictation") {
            var updated = block.text
            updated.insert(AttributedString(insertion), at: index)
            document.setText(target, updated)
        }
        if anchor?.block == target { undoController.externalInsertionAnchor = nil }
        return true
    }

    /// Wire the editor's per-document hooks onto `Document`. After this:
    ///   - `document.undoManager` is the controller's manager (so transactions
    ///     register inverses against it).
    ///   - `document.didCommitTransaction` forwards the transaction diff to
    ///     the host once per commit.
    ///   - this view's installed editor hooks flush any in-flight NSTextView
    ///     text before a transaction snapshots, then revalidate `EditorState`
    ///     after transaction commits and bulk replacements.
    ///     Fresh parse → fresh BlockIDs, so without this `state.cursor` /
    ///     `state.selection` would silently break nav and delete.
    ///   - `undoController.document` points at this document, so the typing
    ///     path in `BlockTextEditor` can call `undoController.transaction(...)`.
    func installUndoApply() {
        document.undoManager = undoController.undoManager
        undoController.document = document
#if os(macOS)
        undoController.routeExternalUndo = { redo in
            guard foreignTextInputHasFocus else { return false }
            let manager = macKeyWindow?.firstResponder?.undoManager
            guard manager !== undoController.undoManager else { return true }
            if redo { manager?.redo() } else { manager?.undo() }
            return true
        }
#endif

        // Single hook for every transaction — forward, undo, or redo —
        // covering both halves of "edit happened": revalidate `EditorState`
        // against the new block set (drops dangling selection/cursor refs
        // when blocks vanish), then forward the diff to the host so its
        // recovery journal + .md stay in sync. Capture by reference:
        // `document`/`state`/`host` are reachable through this struct's
        // stored bindings; reads happen at fire time so the callback sees
        // fresh state. Also drops the layout cache's structural-row
        // cache — any forward/undo/redo can shift which blocks are visible.
        let layoutCache = self.layoutCache
        document.didCommitTransaction = { changes in
            if let delay = document.persistenceDelayForCurrentCommit {
                host.persistCommit(changes: changes, in: document, after: delay)
            } else {
                host.persistCommit(changes: changes, in: document)
            }
        }
        document.didReceiveEditingActivity = {
            host.noteEditingActivity(in: document)
        }
        document.removeEditorHooks(documentHookToken)
        documentHookToken = document.installEditorHooks(Document.EditorHooks(
            preMutation: { [weak undoController] in
                undoController?.flushActiveText?()
            },
            didCommitTransaction: { ops in
                var validIDs: Set<BlockID> = []
                document.walk { block, _, _ in validIDs.insert(block.id) }
                state.revalidate(against: validIDs, fallbackCursor: document.children.first?.id)
                layoutCache.invalidateStructure()
            },
            didReplaceChildren: { replacement in
                // Only a wholesale swap invalidates in-flight typing: the block
                // being edited may not exist any more, so a checkpoint timer
                // firing afterwards would recommit text into a tree that never
                // had it. A reconciled splice leaves the edited block where it
                // was, and cancelling there would silently drop the user's
                // pending undo checkpoint every time a peer appended a block.
                if replacement == .wholesale {
                    undoController.cancelActiveTextCheckpoint?()
                }
                var validIDs: Set<BlockID> = []
                document.walk { block, _, _ in validIDs.insert(block.id) }
                configuration.diagnostics.mode.debug("document children replaced (\(String(describing: replacement), privacy: .public)) — revalidating state against \(validIDs.count, privacy: .public) blocks")
                state.revalidate(against: validIDs, fallbackCursor: document.children.first?.id)
                layoutCache.invalidateStructure()
            }
        ))

        // Expand/collapse changes a block's visibility — drop the cached
        // visible-row layout so the next gesture tick rebuilds it.
        state.onStructureChange = { [weak layoutCache] in
            layoutCache?.invalidateStructure()
        }
    }

    /// The active NSTextView when one's frontmost — wraps the macOS-only
    /// firstResponder probe so callers don't need their own `#if os(macOS)`.
    #if os(macOS)
    var foreignTextInputHasFocus: Bool {
        macKeyWindow?.firstResponder is NSTextView && activeContainedTextView() == nil
    }
    func activeContainedTextView() -> ContainedTextView? {
        macKeyWindow?.firstResponder as? ContainedTextView
    }

    /// `NSApp` is nil until an `NSApplication` exists (for example in a
    /// `swift test` process), and these probes run from editor commands.
    private var macKeyWindow: NSWindow? {
        (NSApp as NSApplication?)?.keyWindow
    }
    #endif

    /// Most editor commands have two shapes: one when an NSTextView is active
    /// (act on `state.editingBlock`), and one when no editor is mounted (act
    /// on the nav selection). The live-text commit happens centrally inside
    /// `mutate(...)`; this helper just picks which closure to call so each
    /// switch arm in `wireEditorCommands` stays a single line.
    func runDualMode(
        edit: (BlockID) -> Void,
        nav: () -> Void
    ) {
        #if os(macOS)
        if activeContainedTextView() != nil, let bid = state.editingBlock {
            edit(bid)
            return
        }
        #endif
        nav()
    }
}
