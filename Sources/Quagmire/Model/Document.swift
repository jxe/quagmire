import Foundation
import Observation

/// Stable identity supplied by the host. The editor does not interpret or
/// derive storage locations from this value.
public struct DocumentID: Hashable, Sendable, CustomStringConvertible {
    private let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// A tree-shaped insertion address: "before child[position] of `parent`".
/// `parent == nil` is the document root. `position` is in `0...parent.children.count`.
public struct DropPath: Hashable, Sendable {
    public let parent: BlockID?
    public let position: Int

    public init(parent: BlockID?, position: Int) {
        self.parent = parent
        self.position = position
    }

    public static func root(at position: Int) -> DropPath {
        DropPath(parent: nil, position: position)
    }
}

/// Document is a tree of blocks. Root-level siblings live in `children`.
/// Class-typed and `@Observable` so SwiftUI subscribes to mutations; Block
/// stays a value type so undo snapshots are cheap (just `children`).
///
/// External mutations must funnel through `transaction(name:_:)` (or its
/// primitives `mutate` / `setText` / `insertSubtree` / `replaceSubtree`),
/// which fires `preMutation` and registers undo. For bulk non-undoable
/// replacement (conflict resolution, reload), use one of the named system
/// replacement methods.
@Observable @MainActor
public final class Document: @MainActor Identifiable {
    public let id: DocumentID
    public var fallbackTitle: String?
    public internal(set) var children: [Block] {
        didSet {
            _parentCache = nil
            _regionCache = nil
        }
    }

    /// Blocks shown with the document but not part of it (see
    /// `DocumentRegion`). Set with `setRegions(_:)`; not saved, not undoable.
    public private(set) var regions: [DocumentRegion] = [] {
        didSet {
            _parentCache = nil
            _regionCache = nil
        }
    }

    @ObservationIgnored
    private var _regionCache: (roots: [Block], ids: Set<BlockID>)?

    /// Derived from `children` (first top-level H1), then the host-supplied
    /// fallback title, then a neutral package fallback.
    public var title: String {
        Document.deriveTitle(from: children, fallback: fallbackTitle ?? "Untitled")
    }

    @ObservationIgnored
    private var _parentCache: [BlockID: BlockID]?

    /// `UndoManager` to register transaction inverses against. Injected by the
    /// editor on mount; nil means transactions still run but don't accumulate
    /// undo history (useful for non-editor mutations like load).
    @ObservationIgnored
    public weak var undoManager: UndoManager?

    /// Editor-supplied hook fired before every transaction's `change` closure.
    /// Used to flush in-flight NSTextView text into the model so the snapshot
    /// captures it. Set by `EditorView` on mount.
    @ObservationIgnored
    public var preMutation: (() -> Void)?

    /// Editor-supplied hook fired after every `transaction` — forward, undo,
    /// or redo — with the diff that takes the doc *from* the prior state *to*
    /// the new state. Forward: the transaction's own pre→post changes. Undo:
    /// the inverted changes. Redo: the forward changes fire again. Same hook for all
    /// three flavours so the editor's emission to the host is symmetric
    /// across the round-trip, and `EditorState` revalidation happens once in
    /// one place regardless of direction.
    @ObservationIgnored
    public var didCommitTransaction: (([DocumentChange]) -> Void)?

    /// Host-neutral identity for one committed transaction. An inverse names
    /// every transaction in the undo entry, in reverse execution order. Redo is
    /// the inverse of the preceding undo transaction, not a replay of old IDs.
    public struct TransactionEvidence: Equatable, Sendable {
        public let id: UUID
        public let inverses: [UUID]
    }

    @ObservationIgnored
    public private(set) var transactionForCurrentCommit: TransactionEvidence?
    @ObservationIgnored private var suppliedTransactionID: UUID?
    /// Join an asynchronous host action to the subsequent editor transaction.
    public func withTransactionIdentity(_ id: UUID, _ action: () -> Void) {
        let previous = suppliedTransactionID
        suppliedTransactionID = id
        defer { suppliedTransactionID = previous }
        action()
    }
    @ObservationIgnored private var inverseTransactions: [UUID] = []
    @ObservationIgnored private weak var coalescedSnapshot: UndoTreeSnapshot?

    /// Explicit same-document duplication evidence, visible only during commit
    /// callbacks. Maps each fresh block ID to the block it was copied from.
    /// This is editor identity evidence; hosts decide how to retain/source-map it.
    @ObservationIgnored
    public private(set) var blockCopiesForCurrentCommit: [BlockID: BlockID] = [:]

    /// Blocks explicitly relocated by this transaction, including their descendants.
    /// Available during commit callbacks; consumers map these editor IDs to source.
    @ObservationIgnored
    public private(set) var movedBlocksForCurrentCommit: Set<BlockID> = []

    private func recordMovedBlocks(_ blocks: [Block]) {
        guard inTransaction else { return }
        for block in blocks {
            movedBlocksForCurrentCommit.insert(block.id)
            recordMovedBlocks(block.children)
        }
    }

    /// Duplicate subtrees with fresh editor identities and explicit copy evidence.
    @discardableResult
    public func insertCopies(of originals: [Block], at target: DropPath) -> [Block] {
        guard !originals.isEmpty else { return [] }
        var inserted: [Block] = []
        transaction(name: originals.count == 1 ? "Duplicate Block" : "Duplicate Blocks") {
            let copies = originals.map { $0.withFreshIDs() }
            if insertSubtrees(copies, at: target) {
                recordBlockCopies(originals: originals, copies: copies)
                inserted = copies
            }
        }
        return inserted
    }

    private func recordBlockCopies(originals: [Block], copies: [Block]) {
        precondition(inTransaction)
        func record(_ source: Block, _ copy: Block) {
            blockCopiesForCurrentCommit[copy.id] = source.id
            for (a,b) in zip(source.children,copy.children) { record(a,b) }
        }
        for (a,b) in zip(originals,copies) { record(a,b) }
    }

    /// Fired for live text-view activity before the periodic typing checkpoint
    /// mutates the document. This is not itself a persistence commit.
    public var didReceiveEditingActivity: (() -> Void)?

    /// Editor-supplied hook fired after a system replacement swaps the tree.
    /// Set by `EditorView` on mount.
    ///
    /// The argument says how the new tree relates to the old one, because the
    /// two cases are genuinely different and the editor should not treat them
    /// alike. `.wholesale` is a fresh parse: nothing about the previous id set
    /// survives, so selection and cursor have to be revalidated and any pending
    /// typing checkpoint is stale. `.reconciled` is a splice into the existing
    /// tree — surviving blocks kept their ids and their parents, so editor
    /// state is still meaningful and undo was rebased rather than discarded.
    @ObservationIgnored
    public var didReplaceChildren: ((DocumentReplacement) -> Void)?

    @ObservationIgnored
    private var editorHookSets: [UUID: EditorHooks] = [:]

    @ObservationIgnored
    private var transactionUndoManagerOverride: UndoManager?

    /// Every outstanding undo entry's pre-mutation tree, reachable so a
    /// reconciled system replacement can rebase it (see `SystemDelta`). The
    /// boxes are owned by the closures registered with `UndoManager`; when it
    /// drops an entry the box deallocates and the weak slot empties, so this
    /// never keeps a tree alive past its undo entry.
    @ObservationIgnored
    private var pendingUndoSnapshots: [WeakUndoSnapshot] = []

    private struct WeakUndoSnapshot {
        weak var box: UndoTreeSnapshot?
    }

    /// Transaction effects still reachable through this document's undo or redo stack.
    /// Does not keep the snapshots alive; hosts may use this horizon for collection.
    public var retainedUndoTransactionIDs: Set<UUID> {
        Set(pendingUndoSnapshots.compactMap { $0.box }.flatMap(\.transactions))
    }

    /// Live snapshot boxes, for tests checking the weak registry.
    var outstandingUndoSnapshotCount: Int {
        pendingUndoSnapshots.reduce(0) { $0 + ($1.box == nil ? 0 : 1) }
    }

    struct EditorHooks {
        var preMutation: () -> Void
        var didCommitTransaction: ([DocumentChange]) -> Void
        var didReplaceChildren: (DocumentReplacement) -> Void
    }

    /// Coalesce window — same `coalesceKey` within this interval is folded into
    /// the previous transaction's undo entry (no new entry registered).
    public static let coalesceInterval: TimeInterval = 1.0

    @ObservationIgnored
    private var lastTransactionKey: AnyHashable?

    @ObservationIgnored
    private var lastTransactionTime: Date?

    /// Set while a `transaction(...)` call is on the stack. A nested call
    /// (typically from inside `preMutation` — e.g. `BlockTextEditor`'s typing
    /// path opens its own transaction to flush text — but also any explicit
    /// nested call) collapses into the outer: it runs its `change` closure
    /// and returns without firing `preMutation`, without snapshotting, and
    /// without registering its own undo entry. The outer transaction's
    /// snapshot captures the post-inner state, so undo of the outer reverses
    /// both as one atomic action.
    @ObservationIgnored
    private var inTransaction: Bool = false

    /// Non-nil only while the callbacks for the outer transaction are firing.
    /// EditorView uses it to route autoexpand through the host's inactivity
    /// coalescer without changing the long-standing transaction callback API.
    @ObservationIgnored
    var persistenceDelayForCurrentCommit: Duration?

    public init(id: DocumentID, children: [Block], fallbackTitle: String? = nil) {
        self.id = id
        self.children = children
        self.fallbackTitle = fallbackTitle
    }

    // MARK: - Transaction (unified mutation + undo entry point)

    /// Mutate the document atomically. Calls register an undo entry against
    /// `undoManager`. If `coalesceKey` matches the previous transaction's key
    /// within `coalesceInterval`, the mutation is applied without registering
    /// a new undo entry — the previous entry's pre-mutation snapshot already
    /// captures the burst's start. Use for typing (`coalesceKey = blockID`)
    /// and any other rapid-fire same-thing mutations; pass `nil` for one-shot
    /// structural edits.
    ///
    /// Fires `preMutation` (editor flush) before the change, then
    /// `enforceHeadingContainment` after — both inside the same atomic
    /// boundary so the registered undo restores a valid tree. Computes the
    /// pre→post `[DocumentChange]` diff, fires
    /// `didCommitTransaction(changes)`, and
    /// returns the diff. Nested transactions absorb into the outer (no new
    /// undo entry, no diff fired) so callers don't double-emit.
    @discardableResult
    public func transaction(
        name: String,
        coalesceKey: AnyHashable? = nil,
        persistenceDelay: Duration? = nil,
        _ change: () -> Void
    ) -> [DocumentChange] {
        // Nested call: absorb into the outer. The outer's snapshot already
        // covers everything before its `change` closure runs, and its
        // `preMutation` already fired. Just apply the change.
        if inTransaction {
            change()
            return []
        }
        inTransaction = true
        blockCopiesForCurrentCommit = [:]
        movedBlocksForCurrentCommit = []
        let transactionID = suppliedTransactionID ?? UUID()
        let inverses = inverseTransactions
        defer { inTransaction = false; blockCopiesForCurrentCommit = [:]; movedBlocksForCurrentCommit = []; transactionForCurrentCommit = nil }

        let now = Date()
        let shouldCoalesce =
            inverses.isEmpty && coalescedSnapshot != nil &&
            coalesceKey != nil &&
            coalesceKey == lastTransactionKey &&
            (lastTransactionTime.map { now.timeIntervalSince($0) < Self.coalesceInterval } == true)

        // Capture `before` (the pre-mutation tree) BEFORE preMutation, so any
        // state mutations the hook triggers via nested transactions (e.g. the
        // typing path's `commitLiveText` flushing in-flight NSTextView text
        // through a nested `transaction`) are also captured in `before`. Undo
        // then reverts the whole logical action — flush + change — as one
        // atomic step. Coalesced transactions still snapshot for the diff;
        // they just skip registering a new undo entry (the burst's first
        // entry already captured the start). `Block` is a value type, so
        // capturing `children` is a cheap shallow Array copy with COW
        // payloads.
        let before = children
        preMutation?()
        for hooks in editorHookSets.values {
            hooks.preMutation()
        }
        change()
        enforceHeadingContainment()
        let changes = DocumentChangeDiff.derive(pre: before, post: children)
        let activeUndoManager = transactionUndoManagerOverride ?? undoManager
        if !shouldCoalesce, let undoManager = activeUndoManager {
            let opensGroup = !undoManager.groupsByEvent
                && undoManager.groupingLevel == 0
                && !undoManager.isUndoing
                && !undoManager.isRedoing
            if opensGroup { undoManager.beginUndoGrouping() }
            defer { if opensGroup { undoManager.endUndoGrouping() } }
            // The inverse of any forward transaction is another transaction
            // that resets `children` to `before`. Routing through the same
            // entry point means undo, redo, and forward share one code path:
            // they each snapshot, diff, register their own inverse, and fire
            // `didCommitTransaction` with the resulting diff. UndoManager
            // tracks the undo/redo direction and routes each newly-registered
            // entry onto the right stack.
            // Boxed rather than captured directly so a later reconciled
            // system replacement can rebase this snapshot instead of the whole
            // stack being thrown away. See `SystemDelta`.
            let snapshot = UndoTreeSnapshot(before)
            snapshot.transactions = [transactionID]
            coalescedSnapshot = snapshot
            pendingUndoSnapshots.removeAll { $0.box == nil }
            pendingUndoSnapshots.append(WeakUndoSnapshot(box: snapshot))
            undoManager.registerUndo(withTarget: self) { doc in
                let prior = doc.inverseTransactions
                doc.inverseTransactions = snapshot.transactions.reversed()
                defer { doc.inverseTransactions = prior }
                doc.transaction(name: name) { doc.children = snapshot.blocks }
            }
            undoManager.setActionName(name)
            lastTransactionKey = coalesceKey
        }
        if shouldCoalesce { coalescedSnapshot?.transactions.append(transactionID) }
        lastTransactionTime = now
        transactionForCurrentCommit = TransactionEvidence(id:transactionID,inverses:inverses)
        persistenceDelayForCurrentCommit = persistenceDelay
        defer { persistenceDelayForCurrentCommit = nil }
        didCommitTransaction?(changes)
        for hooks in editorHookSets.values {
            hooks.didCommitTransaction(changes)
        }
        return changes
    }

    @discardableResult
    func transaction(
        name: String,
        coalesceKey: AnyHashable? = nil,
        persistenceDelay: Duration? = nil,
        undoManager: UndoManager?,
        _ change: () -> Void
    ) -> [DocumentChange] {
        let prior = transactionUndoManagerOverride
        transactionUndoManagerOverride = undoManager
        defer { transactionUndoManagerOverride = prior }
        return transaction(
            name: name,
            coalesceKey: coalesceKey,
            persistenceDelay: persistenceDelay,
            change
        )
    }

    func installEditorHooks(_ hooks: EditorHooks) -> UUID {
        let id = UUID()
        editorHookSets[id] = hooks
        return id
    }

    func removeEditorHooks(_ id: UUID?) {
        guard let id else { return }
        editorHookSets.removeValue(forKey: id)
    }

    /// Break the coalesce window so the next transaction with a `coalesceKey`
    /// starts a fresh undo entry even if the key matches the previous. Called
    /// at edit-session boundaries (focus change, structural ops).
    public func breakCoalescing() {
        lastTransactionKey = nil
        lastTransactionTime = nil
        coalescedSnapshot = nil
    }

    /// Pulls a title out of the first top-level H1, falling back to the
    /// caller-provided default. Does not recurse into containers — a heading
    /// inside a toggle is body content, not the page title.
    /// `nonisolated` so the host can derive titles off MainActor (the body
    /// is pure: walks a `[Block]` and reads `Block.kind`).
    nonisolated public static func deriveTitle(from rootChildren: [Block], fallback: String) -> String {
        for block in rootChildren {
            if case .heading(.h1, let text) = block.kind {
                let s = String(text.characters)
                if !s.isEmpty { return s }
            }
        }
        return fallback
    }

    /// Bulk-replace the entire children list with a new tree. Bypasses undo
    /// and the `preMutation` hook — intended for non-user operations where the
    /// new content is the authoritative state. Clears the parent cache via the
    /// `children` setter's `didSet`, fires `didReplaceChildren(.wholesale)` so
    /// the editor can revalidate selection / cursor against the new BlockID
    /// set, and breaks coalescing so the next user transaction starts a fresh
    /// undo entry (a disk-driven swap shouldn't fold into the prior burst).
    func replaceChildren(_ newChildren: [Block]) {
        children = newChildren
        lastTransactionKey = nil
        lastTransactionTime = nil
        coalescedSnapshot = nil
        // Undo snapshots are whole-tree states. Once a fresh parse replaces the
        // tree, replaying an older snapshot would erase externally-arrived
        // blocks and incorrectly report their hashes as user-authored removals
        // to the recovery journal. `replaceChildrenReconciled` is the path for
        // system changes that *can* be described well enough to keep undo.
        undoManager?.removeAllActions()
        pendingUndoSnapshots.removeAll()
        notifyReplacement(.wholesale)
    }

    /// Bulk-replace with a tree the host built by splicing into this one,
    /// reusing the existing `BlockID`s for every block that survived.
    ///
    /// This is the path for system changes that are not fresh parses: another
    /// window appending blocks, a peer's journal restoring a subtree, a backend
    /// returning a completed document on save. Those arrive routinely — a
    /// backend whose writes come back changed would hit this on every keystroke
    /// burst — so throwing the user's undo history away each time is not an
    /// option.
    ///
    /// Instead the change is described as a `SystemDelta` and applied to every
    /// outstanding undo snapshot, so undoing restores the user's tree *plus*
    /// whatever the system contributed since. Returns `.reconciled` when that
    /// worked. Two shapes cannot be expressed as a rebase — reparenting a block
    /// that already existed, and reordering surviving siblings — and those
    /// degrade to `replaceChildren` and return `.wholesale`: correct, just
    /// lossier for undo. See `SystemDelta` for why they are refused rather than
    /// guessed at.
    @discardableResult
    public func replaceChildrenReconciled(_ newChildren: [Block]) -> DocumentReplacement {
        guard let delta = SystemDelta(from: children, to: newChildren) else {
            replaceChildren(newChildren)
            return .wholesale
        }
        if !delta.isEmpty {
            for slot in pendingUndoSnapshots {
                guard let box = slot.box else { continue }
                box.blocks = delta.rebase(box.blocks)
            }
        }
        pendingUndoSnapshots.removeAll { $0.box == nil }
        children = newChildren
        // Still break coalescing: the next thing the user types should open its
        // own undo entry rather than folding into a burst that predates this.
        lastTransactionKey = nil
        lastTransactionTime = nil
        coalescedSnapshot = nil
        notifyReplacement(.reconciled)
        return .reconciled
    }

    private func notifyReplacement(_ replacement: DocumentReplacement) {
        didReplaceChildren?(replacement)
        for hooks in editorHookSets.values {
            hooks.didReplaceChildren(replacement)
        }
    }

    /// Bulk-replace after an external writer changed the backing document.
    /// Bypasses undo and transaction emission; the new parsed tree is the
    /// authoritative disk state, and its ids are fresh.
    public func replaceChildrenFromExternalReload(_ newChildren: [Block]) {
        replaceChildren(newChildren)
    }

    /// Bulk-replace after Clamshell merged iCloud conflict alternates.
    /// Bypasses undo and transaction emission; the merged tree has already
    /// been persisted through the Clamshell commit path.
    public func replaceChildrenFromConflictResolution(_ newChildren: [Block]) {
        replaceChildren(newChildren)
    }

    /// Bulk-replace after host-owned system work has already handled
    /// persistence/logging separately. Prefer `transaction` for user actions,
    /// and `replaceChildrenReconciled` when the new tree reuses this one's ids.
    public func replaceChildrenFromSystemMutation(_ newChildren: [Block]) {
        replaceChildren(newChildren)
    }

    // MARK: - Generic preorder walkers
    //
    // Read-only walks share `walk(_:visit:)`; mutating ops (mutate / remove /
    // replace) share `mutateFirst(in:id:transform:)`. Together these subsume
    // what used to be 8 near-identical recursive helpers. Public lookups
    // (find / documentOrder / path / preorderPredecessor / subtreeIDs / walk)
    // and the mutation primitives below all build on this pair.

    /// Per-visit signal returned by the read-only walker.
    /// - `continue`: visit children, then continue with the next sibling.
    /// - `skip`: don't visit children of the current block; continue with the next sibling.
    /// - `stop`: terminate the walk immediately.
    enum WalkAction { case `continue`, skip, stop }

    /// Generic preorder walker with early-exit semantics. Returns `true` iff
    /// the walk was stopped (`.stop` returned by `visit`); `false` if it
    /// completed naturally.
    @discardableResult
    private static func walk(
        _ blocks: [Block],
        depth: Int = 0,
        parent: BlockID? = nil,
        visit: (Block, Int, BlockID?) -> WalkAction
    ) -> Bool {
        for block in blocks {
            switch visit(block, depth, parent) {
            case .stop:
                return true
            case .skip:
                continue
            case .continue:
                if walk(block.children, depth: depth + 1, parent: block.id, visit: visit) {
                    return true
                }
            }
        }
        return false
    }

    /// Find the first node with `id` and run `transform` against its enclosing
    /// `siblings` array and `index`. Returns `true` on a match. Used by the
    /// in-place mutation primitives below (`mutate`, `removeSubtree`,
    /// `replaceSubtree`).
    @discardableResult
    private static func mutateFirst(
        in blocks: inout [Block],
        id: BlockID,
        transform: (_ siblings: inout [Block], _ index: Int) -> Void
    ) -> Bool {
        for i in blocks.indices {
            if blocks[i].id == id {
                transform(&blocks, i)
                return true
            }
            if mutateFirst(in: &blocks[i].children, id: id, transform: transform) {
                return true
            }
        }
        return false
    }

    // MARK: - Regions

    /// Replace the document's regions. Not a transaction: regions are not
    /// document content, so this neither registers undo nor reports changes.
    public func setRegions(_ newRegions: [DocumentRegion]) {
        guard newRegions != regions else { return }
        regions = newRegions
    }

    /// Whether `blockID` is a region's heading row or one of its blocks.
    public func isRegionBlock(_ blockID: BlockID) -> Bool {
        regionLayout.ids.contains(blockID)
    }

    /// The region whose heading row or blocks include `blockID`.
    public func region(containing blockID: BlockID) -> DocumentRegion? {
        guard isRegionBlock(blockID) else { return nil }
        return regions.first { region in
            region.id == blockID || regionRoot(region).children.contains { Self.contains($0, blockID) }
        }
    }

    /// The rows the editor shows: the document's blocks, then each region as
    /// a heading over its blocks. Queries (`find`, `parent`, `walk`,
    /// `documentOrder`) answer over these; mutations reach only `children`.
    var displayedChildren: [Block] {
        regions.isEmpty ? children : children + regionLayout.roots
    }

    private var regionLayout: (roots: [Block], ids: Set<BlockID>) {
        if let cached = _regionCache { return cached }
        var ids: Set<BlockID> = []
        var roots: [Block] = []
        if !regions.isEmpty {
            var authored: Set<BlockID> = []
            Self.walk(children) { block, _, _ in
                authored.insert(block.id)
                return .continue
            }
            for region in regions where !authored.contains(region.id) && !ids.contains(region.id) {
                var root = regionRoot(region)
                // A block the document also holds stays the document's.
                root.children = root.children.filter { block in
                    var clashes = false
                    Self.walk([block]) { b, _, _ in
                        if authored.contains(b.id) || ids.contains(b.id) { clashes = true; return .stop }
                        return .continue
                    }
                    return !clashes
                }
                Self.walk([root]) { block, _, _ in
                    ids.insert(block.id)
                    return .continue
                }
                roots.append(root)
            }
        }
        _regionCache = (roots, ids)
        return (roots, ids)
    }

    private func regionRoot(_ region: DocumentRegion) -> Block {
        .heading(level: region.headingLevel, text: region.title, id: region.id, children: region.blocks)
    }

    private static func contains(_ block: Block, _ id: BlockID) -> Bool {
        block.id == id || block.children.contains { contains($0, id) }
    }

    // MARK: - Find / walk

    /// Returns the block with the given id, anywhere in the tree, regions
    /// included.
    public func find(_ blockID: BlockID) -> Block? {
        var found: Block?
        Self.walk(displayedChildren) { block, _, _ in
            if block.id == blockID {
                found = block
                return .stop
            }
            return .continue
        }
        return found
    }

    /// IndexPath from the root. `[0]` is the first top-level block; `[2, 1]`
    /// is `children[2].children[1]`.
    public func path(to blockID: BlockID) -> IndexPath? {
        var found: IndexPath?
        Self.walkWithIndices(children) { block, indices in
            if block.id == blockID {
                found = IndexPath(indexes: indices)
                return .stop
            }
            return .continue
        }
        return found
    }

    /// Returns the BlockID of `blockID`'s direct parent, or `nil` if it's a
    /// root-level block (or not in the tree).
    public func parent(of blockID: BlockID) -> BlockID? {
        ensureParentCache()
        return _parentCache?[blockID]
    }

    private func ensureParentCache() {
        if _parentCache != nil { return }
        var cache: [BlockID: BlockID] = [:]
        Self.walk(displayedChildren) { block, _, parent in
            if let parent { cache[block.id] = parent }
            return .continue
        }
        _parentCache = cache
    }

    /// All ids in `blockID`'s subtree, including `blockID` itself.
    public func subtreeIDs(of blockID: BlockID) -> Set<BlockID> {
        guard let block = find(blockID) else { return [] }
        var out: Set<BlockID> = []
        Self.walk([block]) { b, _, _ in
            out.insert(b.id)
            return .continue
        }
        return out
    }

    /// Preorder document-order index of `blockID` (0 = first top-level block).
    /// Used to sort selections that span subtrees.
    public func documentOrder(of blockID: BlockID) -> Int? {
        var counter = 0
        var found: Int?
        Self.walk(displayedChildren) { block, _, _ in
            if block.id == blockID {
                found = counter
                return .stop
            }
            counter += 1
            return .continue
        }
        return found
    }

    /// The block immediately preceding `blockID` in preorder traversal — i.e.
    /// the block "above" it visually if everything is expanded. Used by the
    /// recovery layer to anchor lost-block records.
    public func preorderPredecessor(of blockID: BlockID) -> BlockID? {
        var previous: BlockID?
        var found: BlockID?
        Self.walk(displayedChildren) { block, _, _ in
            if block.id == blockID {
                found = previous
                return .stop
            }
            previous = block.id
            return .continue
        }
        return found
    }

    /// Preorder walk yielding (block, depth, parentID?) for every node,
    /// regions included.
    public func walk(_ visit: (_ block: Block, _ depth: Int, _ parent: BlockID?) -> Void) {
        Self.walk(displayedChildren) { block, depth, parent in
            visit(block, depth, parent)
            return .continue
        }
    }

    /// Internal walker variant that exposes the `[Int]` child-index stack so
    /// `path(to:)` can reconstruct an `IndexPath`. Kept fileprivate — the
    /// public `walk(_:)` and the `WalkAction`-returning `walk(_:visit:)` are
    /// the two ergonomic surfaces.
    @discardableResult
    private static func walkWithIndices(
        _ blocks: [Block],
        indices: [Int] = [],
        visit: (Block, [Int]) -> WalkAction
    ) -> Bool {
        for (i, block) in blocks.enumerated() {
            let here = indices + [i]
            switch visit(block, here) {
            case .stop:
                return true
            case .skip:
                continue
            case .continue:
                if walkWithIndices(block.children, indices: here, visit: visit) {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Mutation primitives

    /// Apply a transform to the block at `blockID` in place. Returns `true` if
    /// the block was found and the transform applied. The transform receives
    /// an `inout Block` so callers can patch `kind` and/or `children`.
    @discardableResult
    public func mutate(_ blockID: BlockID, _ transform: (inout Block) -> Void) -> Bool {
        let didMutate = Self.mutateFirst(in: &children, id: blockID) { siblings, i in
            transform(&siblings[i])
        }
        if didMutate { _parentCache = nil }
        return didMutate
    }

    /// Convenience: replace the text on `blockID` (uses `Block.withText`).
    @discardableResult
    public func setText(_ blockID: BlockID, _ newText: AttributedString) -> Bool {
        mutate(blockID) { $0 = $0.withText(newText) }
    }

    /// Remove the subtree rooted at `blockID` and return it. Returns `nil` if
    /// the id isn't found.
    @discardableResult
    public func removeSubtree(_ blockID: BlockID) -> Block? {
        var removed: Block?
        Self.mutateFirst(in: &children, id: blockID) { siblings, i in
            removed = siblings.remove(at: i)
        }
        if removed != nil { _parentCache = nil }
        return removed
    }

    /// Remove the block at `blockID` and splice its children into its place
    /// in the parent's children array. Returns the removed block with its
    /// children stripped (so callers recording a deletion don't double-count
    /// the lifted body). Returns `nil` if the id isn't found.
    @discardableResult
    public func removeBlockLiftingChildren(_ blockID: BlockID) -> Block? {
        var husk: Block?
        Self.mutateFirst(in: &children, id: blockID) { siblings, i in
            var removed = siblings.remove(at: i)
            let lifted = removed.children
            removed.children = []
            siblings.insert(contentsOf: lifted, at: i)
            husk = removed
        }
        if husk != nil { _parentCache = nil }
        return husk
    }

    /// Insert a subtree at the given drop path. Returns `false` if the parent
    /// id is unknown or the position is out of range.
    @discardableResult
    public func insertSubtree(_ block: Block, at path: DropPath) -> Bool {
        let success = insertSubtrees([block], at: path)
        return success
    }

    @discardableResult
    public func insertSubtrees(_ blocks: [Block], at path: DropPath) -> Bool {
        if blocks.isEmpty { return true }
        let success: Bool
        if let parentID = path.parent {
            success = mutate(parentID) { parent in
                let pos = max(0, min(path.position, parent.children.count))
                parent.children.insert(contentsOf: blocks, at: pos)
            }
        } else {
            let pos = max(0, min(path.position, children.count))
            children.insert(contentsOf: blocks, at: pos)
            success = true
        }
        if success { _parentCache = nil }
        return success
    }

    /// Replace the subtree at `blockID` with `replacements` (a flat list that
    /// becomes the new sibling sequence at that position). Used by mention
    /// commit, autotransforms, and turn-into.
    @discardableResult
    public func replaceSubtree(_ blockID: BlockID, with replacements: [Block]) -> Bool {
        let success = Self.mutateFirst(in: &children, id: blockID) { siblings, i in
            siblings.replaceSubrange(i...i, with: replacements)
        }
        if success { _parentCache = nil }
        return success
    }

    // MARK: - Selection helpers

    /// Reduce a selection to its minimal subtree-roots (drop any id that's a
    /// descendant of another selected id). Returned in document order.
    public func selectionSubtreeRoots(_ ids: Set<BlockID>) -> [BlockID] {
        guard !ids.isEmpty else { return [] }
        var coveredDescendants: Set<BlockID> = []
        for id in ids {
            guard let block = find(id) else { continue }
            Self.walk(block.children) { b, _, _ in
                coveredDescendants.insert(b.id)
                return .continue
            }
        }
        let roots = ids.subtracting(coveredDescendants)
        return roots.sorted { (a, b) in
            (documentOrder(of: a) ?? .max) < (documentOrder(of: b) ?? .max)
        }
    }

    // MARK: - Validity predicates

    /// Can this block be indented? True iff it has a previous sibling under
    /// its current parent that is structurally permitted to contain it.
    public func canIndent(_ blockID: BlockID) -> Bool {
        guard !isRegionBlock(blockID),
              let block = find(blockID),
              let (siblings, indexInParent) = sibling(of: blockID),
              indexInParent > 0 else { return false }
        let prevSibling = siblings[indexInParent - 1]
        return prevSibling.canContain(block)
    }

    /// Can this block be outdented? True iff its parent isn't the root, AND
    /// the grandparent (or root) can structurally contain this block.
    /// Heading-containment caveat: outdenting a child of a heading would
    /// land it as a sibling of the heading, but the heading-containment
    /// invariant immediately re-folds it back. So refuse the op upfront —
    /// `Tab`/`Shift-Tab` on a heading-child grays out instead of no-op'ing.
    /// The reverse case is allowed: a heading nested in a list item under a
    /// heading it can't sit in (an H1 inside a bullet inside an H1) outdents,
    /// and heading containment lifts it out to the scope where it belongs.
    public func canOutdent(_ blockID: BlockID) -> Bool {
        guard !isRegionBlock(blockID),
              let block = find(blockID),
              let parentID = parent(of: blockID),
              let parentBlock = find(parentID) else { return false }
        if parentBlock.isHeading {
            return false
        }
        // Grandparent: if parent is itself root-level, "outdent to root" is
        // always allowed. Otherwise the grandparent must structurally accept.
        if let grandparentID = parent(of: parentBlock.id) {
            guard let grand = find(grandparentID) else { return false }
            return grand.canContain(block) || Self.headingContainmentLifts(block, outOf: grand)
        }
        return true
    }

    /// True when `block` is a heading that `parent`, also a heading, can't
    /// contain. Inserted into that parent's body, it is lifted out by
    /// `enforceHeadingContainment` and takes the following body with it, the
    /// way the same lines would read in Markdown.
    static func headingContainmentLifts(_ block: Block, outOf parent: Block) -> Bool {
        parent.isHeading && block.isHeading && !parent.canContain(block)
    }

    /// Can the given subtree-roots be dropped at this path? Rejects:
    /// - dropping any moving id into its own descendants (cycle),
    /// - dropping into a leaf (parent must be a container),
    /// - dropping a heading where containment-by-level is violated, unless
    ///   `liftingHeadings` is set: then a heading may land in a heading body
    ///   it can't belong to, and heading containment lifts it out.
    public func canDrop(ids: [BlockID], to path: DropPath, liftingHeadings: Bool = false) -> Bool {
        guard !ids.isEmpty, !ids.contains(where: isRegionBlock) else { return false }
        if let parentID = path.parent, isRegionBlock(parentID) { return false }
        // Cycle check: target.parent must not be inside any moving subtree.
        if let targetParentID = path.parent {
            for id in ids {
                if subtreeIDs(of: id).contains(targetParentID) { return false }
            }
        }
        // Containment check: each moved subtree-root must be acceptable to
        // the target parent.
        if let parentID = path.parent {
            guard let parentBlock = find(parentID), parentBlock.isContainer else { return false }
            for id in ids {
                guard let block = find(id) else { return false }
                guard parentBlock.canContain(block)
                    || (liftingHeadings && Self.headingContainmentLifts(block, outOf: parentBlock))
                else { return false }
            }
        }
        return true
    }

    /// Can these subtrees, which are not in this document, be inserted at
    /// `path`? The parent must be a container that accepts each root.
    public func canInsert(_ blocks: [Block], at path: DropPath) -> Bool {
        guard !blocks.isEmpty else { return false }
        guard let parentID = path.parent else { return true }
        guard !isRegionBlock(parentID), let parent = find(parentID), parent.isContainer else { return false }
        return blocks.allSatisfy(parent.canContain)
    }

    // MARK: - Indent / outdent / slide

    /// Move `blockID` to be the last child of its previous sibling under the
    /// same parent. Returns `true` on success.
    @discardableResult
    public func indent(_ blockID: BlockID) -> Bool {
        guard canIndent(blockID),
              let (siblings, indexInParent) = sibling(of: blockID) else { return false }
        let prevSibling = siblings[indexInParent - 1]
        let target = DropPath(parent: prevSibling.id, position: prevSibling.children.count)
        return indentSubtrees([blockID], to: target)
    }

    /// Move `blockID` to be the next sibling of its parent. Returns `true` on success.
    @discardableResult
    public func outdent(_ blockID: BlockID) -> Bool {
        guard canOutdent(blockID),
              let parentID = parent(of: blockID) else { return false }
        let grandparentID = parent(of: parentID)
        let siblingsAtGrandparent: [Block] = grandparentID.flatMap(find)?.children ?? children
        guard let parentIndex = siblingsAtGrandparent.firstIndex(where: { $0.id == parentID }) else { return false }
        return outdentSubtrees([blockID], to: DropPath(parent: grandparentID, position: parentIndex + 1))
    }

    /// Tab on a contiguous sibling slab: move it to `target` (the end of the
    /// previous sibling's children), then let its list items join the list
    /// they land in.
    @discardableResult
    public func indentSubtrees(_ roots: [BlockID], to target: DropPath) -> Bool {
        guard moveSubtrees(roots, to: target) else { return false }
        joinNeighboringList(roots)
        return true
    }

    /// Shift-Tab on a contiguous sibling slab: move it to `target` (just after
    /// its parent), keeping the outline's reading order and list kinds the
    /// way the same edit reads in Markdown:
    ///
    /// - When a list item leaves a list item, the siblings that followed it
    ///   come along as its children, so they stay below it instead of jumping
    ///   above it. (`1. foo / - a / - b / - c`, outdent `b`: `c` nests
    ///   under `b`.)
    /// - Bullets and numbered items take the kind of the list they land in
    ///   (`1. foo / - a`, outdent `a`: it becomes `2. a`).
    @discardableResult
    public func outdentSubtrees(_ roots: [BlockID], to target: DropPath) -> Bool {
        let followers = followersCarriedByOutdent(roots)
        guard moveSubtrees(roots, to: target, liftingHeadings: true) else { return false }
        if let last = roots.last, !followers.isEmpty, let lastBlock = find(last) {
            moveSubtrees(followers, to: DropPath(parent: last, position: lastBlock.children.count))
        }
        joinNeighboringList(roots)
        return true
    }

    /// The siblings after an outdented slab that it takes along as children:
    /// only when the slab leaves a list item and its last block is a list
    /// item that can hold them.
    private func followersCarriedByOutdent(_ roots: [BlockID]) -> [BlockID] {
        guard let first = roots.first, let last = roots.last,
              let parentID = parent(of: first),
              let parentBlock = find(parentID), parentBlock.isListItem,
              let lastBlock = find(last), lastBlock.isListItem
        else { return [] }
        let siblings = parentBlock.children
        guard let lastIndex = siblings.firstIndex(where: { $0.id == last }) else { return [] }
        return siblings[(lastIndex + 1)...].filter { lastBlock.canContain($0) }.map(\.id)
    }

    /// Bullets and numbered items among `roots` (a contiguous sibling slab)
    /// take the kind of the bullet or numbered sibling just before the slab,
    /// or else just after it, so an item moved by Tab or Shift-Tab joins the
    /// list it lands in instead of starting a list of its own. To-dos are left
    /// alone, and so is everything when no neighbour is a bullet or number.
    func joinNeighboringList(_ roots: [BlockID]) {
        guard let first = roots.first else { return }
        let siblings: [Block] = parent(of: first).flatMap(find)?.children ?? children
        let positions = roots.compactMap { id in siblings.firstIndex { $0.id == id } }.sorted()
        guard let low = positions.first, let high = positions.last else { return }

        func listKind(_ block: Block) -> Bool? {
            switch block.kind {
            case .bullet: return false
            case .numbered: return true
            default: return nil
            }
        }
        let before = low > 0 ? listKind(siblings[low - 1]) : nil
        let after = high + 1 < siblings.count ? listKind(siblings[high + 1]) : nil
        guard let numbered = before ?? after else { return }

        for id in roots {
            mutate(id) { block in
                switch block.kind {
                case .bullet(let text) where numbered:
                    block.kind = .numbered(text: text)
                case .numbered(let text) where !numbered:
                    block.kind = .bullet(text: text)
                default:
                    break
                }
            }
        }
    }

    /// Returns the (siblings, indexInParent) for `blockID`, looking at root if
    /// the block is top-level.
    private func sibling(of blockID: BlockID) -> (siblings: [Block], indexInParent: Int)? {
        if let parentID = parent(of: blockID), let parentBlock = find(parentID) {
            guard let i = parentBlock.children.firstIndex(where: { $0.id == blockID }) else { return nil }
            return (parentBlock.children, i)
        }
        if let i = children.firstIndex(where: { $0.id == blockID }) {
            return (children, i)
        }
        return nil
    }

    /// Can the given contiguous sibling slab slide by one outline step?
    public func canSlideSiblings(
        _ ids: Set<BlockID>,
        by delta: Int,
        skippingHeadingIDs: Set<BlockID> = []
    ) -> Bool {
        slidePlan(for: ids, by: delta, skippingHeadingIDs: skippingHeadingIDs) != nil
    }

    private struct SlidePlan {
        let orderedIDs: [BlockID]
        let movedBlocks: [Block]
        let target: DropPath
        /// The slab lands just under the page title's line, ahead of the
        /// title's body, instead of trading places with the title.
        var landsUnderPageTitle = false
    }

    /// Resolve a contiguous sibling slab move without mutating the document.
    ///
    /// Option-arrow movement is an outline reorder operation, not an implicit
    /// indent command. Headings are the one exception: because heading bodies
    /// render flush with their heading, sliding across a heading boundary may
    /// enter the heading body. Structural containers (toggles, list
    /// items) are skipped as whole subtrees; Tab/Shift-Tab are the explicit
    /// hierarchy-changing commands for those.
    ///
    /// A heading slab treats a neighbouring heading it can't enter (same or
    /// higher level) as opaque and trades places with it one section at a
    /// time. At the end of a list item it steps out first, like Shift-Tab.
    private func slidePlan(
        for ids: Set<BlockID>,
        by delta: Int,
        skippingHeadingIDs: Set<BlockID>
    ) -> SlidePlan? {
        guard delta == -1 || delta == 1, !ids.isEmpty, !ids.contains(where: isRegionBlock) else { return nil }
        let parentID = parent(of: ids.first!)
        for id in ids where parent(of: id) != parentID { return nil }

        let siblings: [Block] = parentID.flatMap(find)?.children ?? children
        let positions = ids.compactMap { id in siblings.firstIndex { $0.id == id } }.sorted()
        guard positions.count == ids.count else { return nil }
        guard positions == Array(positions.first!...positions.last!) else { return nil }

        let first = positions.first!
        let last = positions.last!
        let orderedIDs = positions.map { siblings[$0].id }
        let movedBlocks = positions.map { siblings[$0] }
        let movedBlocksAreHeadings = movedBlocks.allSatisfy(\.isHeading)
        let target: DropPath

        func isOpaque(_ heading: Block) -> Bool {
            skippingHeadingIDs.contains(heading.id)
                || (movedBlocksAreHeadings && movedBlocks.contains { !heading.canContain($0) })
        }

        // Open headings are outline envelopes: moving across one enters its
        // visible body. A closed heading is opaque, so keep walking past a
        // consecutive closed run. Heading slabs can remain at the surrounding
        // scope; non-heading slabs need the first later/earlier open heading
        // body (or a pre-heading slot) to remain visible after heading
        // containment is re-applied.
        func targetMovingDownPastClosedHeadings(
            in targetSiblings: [Block],
            startingAt start: Int,
            parent targetParent: BlockID?,
            sourceSharesTargetSiblings: Bool
        ) -> DropPath? {
            var end = start
            while end < targetSiblings.count,
                  targetSiblings[end].isHeading,
                  isOpaque(targetSiblings[end]) {
                end += 1
                if movedBlocksAreHeadings { break }
            }
            guard end > start else { return nil }

            if movedBlocksAreHeadings {
                // When the source is in this same sibling array it is removed
                // before insertion, so the skipped run shifts left by the
                // width of the selected slab.
                let position = sourceSharesTargetSiblings
                    ? first + (end - start)
                    : end
                return DropPath(parent: targetParent, position: position)
            }

            guard end < targetSiblings.count,
                  targetSiblings[end].isHeading,
                  !isOpaque(targetSiblings[end])
            else { return nil }
            return DropPath(parent: targetSiblings[end].id, position: 0)
        }

        func targetMovingUpPastClosedHeadings(
            in targetSiblings: [Block],
            startingAt start: Int,
            parent targetParent: BlockID?
        ) -> DropPath? {
            var before = start
            while before >= 0,
                  targetSiblings[before].isHeading,
                  isOpaque(targetSiblings[before]) {
                before -= 1
                if movedBlocksAreHeadings { break }
            }
            guard before < start else { return nil }

            if movedBlocksAreHeadings {
                return DropPath(parent: targetParent, position: before + 1)
            }
            if before >= 0, targetSiblings[before].isHeading {
                let heading = targetSiblings[before]
                return DropPath(parent: heading.id, position: heading.children.count)
            }
            return DropPath(parent: targetParent, position: before + 1)
        }

        if delta < 0 {
            if first == 0 {
                guard let parentID, let parentBlock = find(parentID) else { return nil }
                let grandparentID = parent(of: parentID)
                let outerSiblings: [Block] = grandparentID.flatMap(find)?.children ?? children
                guard let parentIndex = outerSiblings.firstIndex(where: { $0.id == parentBlock.id }) else { return nil }
                if parentIndex > 0,
                   outerSiblings[parentIndex - 1].isHeading,
                   isOpaque(outerSiblings[parentIndex - 1]) {
                    guard let skippedTarget = targetMovingUpPastClosedHeadings(
                        in: outerSiblings,
                        startingAt: parentIndex - 1,
                        parent: grandparentID
                    ) else { return nil }
                    target = skippedTarget
                } else {
                    target = DropPath(parent: grandparentID, position: parentIndex)
                }
            } else {
                let previousSibling = siblings[first - 1]
                if previousSibling.isHeading {
                    if isOpaque(previousSibling) {
                        guard let skippedTarget = targetMovingUpPastClosedHeadings(
                            in: siblings,
                            startingAt: first - 1,
                            parent: parentID
                        ) else { return nil }
                        target = skippedTarget
                    } else {
                        target = DropPath(parent: previousSibling.id, position: previousSibling.children.count)
                    }
                } else {
                    target = DropPath(parent: parentID, position: first - 1)
                }
            }
        } else {
            let nextPosition = last + 1
            if nextPosition >= siblings.count {
                guard let parentID, var parentBlock = find(parentID) else { return nil }
                var grandparentID = parent(of: parentID)
                var outerSiblings: [Block] = grandparentID.flatMap(find)?.children ?? children
                guard var parentIndex = outerSiblings.firstIndex(where: { $0.id == parentBlock.id }) else { return nil }
                // A heading that ends its parent heading's section shares
                // that section's end: landing just after it would be folded
                // straight back into it. Climb through such headings to the
                // first one with something after it.
                if !movedBlocksAreHeadings {
                    while parentBlock.isHeading, parentIndex + 1 >= outerSiblings.count,
                          let enclosingID = grandparentID,
                          let enclosing = find(enclosingID), enclosing.isHeading {
                        parentBlock = enclosing
                        grandparentID = parent(of: enclosingID)
                        outerSiblings = grandparentID.flatMap(find)?.children ?? children
                        guard let index = outerSiblings.firstIndex(where: { $0.id == enclosingID }) else { return nil }
                        parentIndex = index
                    }
                    // The last section of the page: nowhere further down.
                    if parentBlock.isHeading, parentIndex + 1 >= outerSiblings.count { return nil }
                }
                let nextOuterPosition = parentIndex + 1
                if nextOuterPosition < outerSiblings.count,
                   outerSiblings[nextOuterPosition].isHeading,
                   !movedBlocksAreHeadings {
                    let nextHeading = outerSiblings[nextOuterPosition]
                    if isOpaque(nextHeading) {
                        guard let skippedTarget = targetMovingDownPastClosedHeadings(
                            in: outerSiblings,
                            startingAt: nextOuterPosition,
                            parent: grandparentID,
                            sourceSharesTargetSiblings: false
                        ) else { return nil }
                        target = skippedTarget
                    } else {
                        target = DropPath(parent: nextHeading.id, position: 0)
                    }
                } else {
                    target = DropPath(parent: grandparentID, position: nextOuterPosition)
                }
            } else {
                let nextSibling = siblings[nextPosition]
                if nextSibling.isHeading {
                    if isOpaque(nextSibling) {
                        guard let skippedTarget = targetMovingDownPastClosedHeadings(
                            in: siblings,
                            startingAt: nextPosition,
                            parent: parentID,
                            sourceSharesTargetSiblings: true
                        ) else { return nil }
                        target = skippedTarget
                    } else {
                        target = DropPath(parent: nextSibling.id, position: 0)
                    }
                } else {
                    // After removal, the old next sibling occupies `first`.
                    // Inserting at `first + 1` places the slab just after it,
                    // skipping any structural subtree it owns.
                    target = DropPath(parent: parentID, position: first + 1)
                }
            }
        }

        // Nothing moves above the page title (a leading H1). A heading slab
        // that would trade places with it lands just under the title line
        // instead, ahead of the title's body; anything else stops.
        if delta < 0, target.parent == nil, target.position == 0,
           let title = children.first, title.headingLevel == .h1,
           !ids.contains(title.id) {
            guard parentID == nil, first == 1, movedBlocksAreHeadings,
                  !title.children.isEmpty
            else { return nil }
            return SlidePlan(
                orderedIDs: orderedIDs,
                movedBlocks: movedBlocks,
                target: DropPath(parent: nil, position: 1),
                landsUnderPageTitle: true
            )
        }

        // Moving down, a heading slab may land in a heading body it can't
        // belong to (stepping out of a list item); containment lifts it out.
        guard canDrop(ids: orderedIDs, to: target, liftingHeadings: delta > 0) else { return nil }
        return SlidePlan(orderedIDs: orderedIDs, movedBlocks: movedBlocks, target: target)
    }

    /// Move a contiguous slab of sibling subtrees up or down by one outline
    /// step. Requires all `ids` to be siblings under one parent. Headings act
    /// as section envelopes; toggles/list items are skipped as whole
    /// structural subtrees unless the slab is explicitly inside them.
    @discardableResult
    public func slideSiblings(
        _ ids: Set<BlockID>,
        by delta: Int,
        skippingHeadingIDs: Set<BlockID> = []
    ) -> Bool {
        guard let plan = slidePlan(
            for: ids,
            by: delta,
            skippingHeadingIDs: skippingHeadingIDs
        ) else { return false }
        recordMovedBlocks(plan.movedBlocks)
        for id in plan.orderedIDs { removeSubtree(id) }
        if plan.landsUnderPageTitle, let title = children.first {
            // Title line, then the slab, then the title's old body; heading
            // containment folds that body into the slab's last section.
            children = [title.withChildren([])] + plan.movedBlocks
                + title.children + Array(children.dropFirst())
            enforceHeadingContainment()
            return true
        }
        return insertSubtrees(plan.movedBlocks, at: plan.target)
    }

    // MARK: - Bulk move (drop)

    /// Move the given subtrees to `target` in one go. Validates with
    /// `canDrop` first. Preserves document order of the moved blocks.
    ///
    /// Adjusts `target.position` for source blocks that lived under
    /// `target.parent` at a position before the drop slot — without this,
    /// dragging a block forward within the same parent lands it one slot
    /// later than intended (because removing the source shifts the trailing
    /// siblings down by one before the insert).
    @discardableResult
    public func moveSubtrees(_ ids: [BlockID], to target: DropPath, liftingHeadings: Bool = false) -> Bool {
        guard canDrop(ids: ids, to: target, liftingHeadings: liftingHeadings) else { return false }

        // Snapshot the source positions in target.parent BEFORE removal so
        // we can compute "how many source blocks were before the target".
        let preSiblings: [Block] = target.parent.flatMap(find)?.children ?? children
        let removalsBeforeTarget = ids.compactMap { id -> Int? in
            preSiblings.firstIndex(where: { $0.id == id })
        }.filter { $0 < target.position }.count

        // Collect the subtrees in document order before removing them.
        let ordered = ids.sorted { (a, b) in
            (documentOrder(of: a) ?? .max) < (documentOrder(of: b) ?? .max)
        }
        var collected: [Block] = []
        for id in ordered {
            if let removed = removeSubtree(id) {
                collected.append(removed)
            }
        }

        // Apply the pre-removal adjustment, then clamp to the now-shorter
        // children count.
        let postCount: Int
        if let targetParent = target.parent {
            postCount = find(targetParent)?.children.count ?? 0
        } else {
            postCount = children.count
        }
        let adjustedPosition = max(0, min(target.position - removalsBeforeTarget, postCount))
        let dropPath = DropPath(parent: target.parent, position: adjustedPosition)
        recordMovedBlocks(collected)
        return insertSubtrees(collected, at: dropPath)
    }

    // MARK: - Heading-containment invariant

    /// Re-fold the tree so every heading owns its body (subsequent siblings
    /// up to the next heading at same-or-higher level), and every leaf has
    /// no orphan children. Idempotent: a tree that already satisfies the
    /// invariants survives unchanged.
    ///
    /// Called by the editor's `mutate(_:_:)` after every structural change so
    /// the user can't observe an intermediate state where, e.g., a paragraph
    /// is a sibling of a heading instead of its child. Cheap on small docs
    /// (single tree walk).
    public func enforceHeadingContainment() {
        let lifted = Self.liftLeafOrphans(children)
        children = Self.applyHeadingContainment(lifted)
        _parentCache = nil
    }

    /// Promote any orphan children of leaf blocks (paragraphs, code blocks,
    /// dividers, document links, images, quotes) to siblings just after the leaf.
    /// Recursive — children are normalized before checking the parent's
    /// leaf-status, so a deeply-nested orphan bubbles up cleanly.
    private static func liftLeafOrphans(_ blocks: [Block]) -> [Block] {
        let recursed: [Block] = blocks.map { block in
            block.children.isEmpty ? block : block.withChildren(liftLeafOrphans(block.children))
        }
        var out: [Block] = []
        for block in recursed {
            if !block.isContainer && !block.children.isEmpty {
                out.append(block.withChildren([]))
                out.append(contentsOf: block.children)
            } else {
                out.append(block)
            }
        }
        return out
    }

    /// Re-apply heading containment scope-by-scope. Each scope (root or any
    /// container's children list) is flattened across heading boundaries,
    /// then re-folded so headings capture exactly their valid body.
    private static func applyHeadingContainment(_ blocks: [Block]) -> [Block] {
        // Recurse into every container's children so each subscope is fixed
        // before we re-fold at this scope. Both heading containers and
        // structural containers participate — a structural container's
        // children might also need heading-fold.
        let recursed: [Block] = blocks.map { block in
            block.children.isEmpty ? block : block.withChildren(applyHeadingContainment(block.children))
        }
        return foldHeadings(flattenHeadings(recursed))
    }

    /// Walk siblings; for every heading, emit the heading (with its children
    /// stripped) followed by the recursively-flattened original children.
    /// Non-heading containers (toggle/list-item) keep their fixed
    /// children intact — they're opaque from heading-fold's perspective.
    private static func flattenHeadings(_ blocks: [Block]) -> [Block] {
        var out: [Block] = []
        for block in blocks {
            if case .heading = block.kind {
                out.append(block.withChildren([]))
                out.append(contentsOf: flattenHeadings(block.children))
            } else {
                out.append(block)
            }
        }
        return out
    }

    /// Fold a flat sibling sequence into a tree by heading containment: a
    /// heading at level L captures every subsequent sibling until the next
    /// heading at level ≤ L. (Higher rawValue = deeper level; H1 = 1, H2 = 2.)
    /// Same algorithm the parser uses post-`parseMarkdown`; exposed here so
    /// the editor can re-apply it after live mutations.
    public static func foldHeadings(_ blocks: [Block]) -> [Block] {
        var rootChildren: [Block] = []
        var stack: [(block: Block, level: HeadingLevel)] = []

        func appendChild(_ child: Block) {
            if stack.isEmpty {
                rootChildren.append(child)
            } else {
                stack[stack.count - 1].block.children.append(child)
            }
        }
        func popOne() {
            let popped = stack.removeLast()
            if stack.isEmpty {
                rootChildren.append(popped.block)
            } else {
                stack[stack.count - 1].block.children.append(popped.block)
            }
        }

        for block in blocks {
            if case .heading(let level, _) = block.kind {
                while let top = stack.last, top.level.rawValue >= level.rawValue {
                    popOne()
                }
                stack.append((block: block, level: level))
            } else {
                appendChild(block)
            }
        }
        while !stack.isEmpty { popOne() }
        return rootChildren
    }
}
