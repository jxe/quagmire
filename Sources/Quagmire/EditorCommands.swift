import SwiftUI

/// Bridge for the host's menu bar (and any other out-of-editor surface) to call
/// into the currently-focused `EditorView`. EditorView creates one instance,
/// installs its `perform` / `can` handlers, and publishes via
/// `.focusedSceneValue(\.editorCommands, ...)`. Menu items read the focused
/// value and dispatch via `commands.perform(.someAction)` — no-op when no
/// editor is focused.
///
/// Mirrors the `DocumentUndoController` pattern: a class instance lets menu
/// commands act on whichever editor is frontmost without us having to plumb
/// per-window references everywhere.
@MainActor
public final class EditorCommands {
    public var perform: (EditorAction) -> Void = { _ in }
    /// Return keyboard focus from a host surface to page navigation, retaining
    /// the current block selection. Unlike Escape, this does not dismiss menus.
    public var focusNavigation: () -> Void = {}
    /// Validity predicates for menu gray-out — defaults to `true` so menus
    /// stay enabled when no editor is focused (the menu item itself is
    /// disabled when `commands` is nil).
    public var can: (EditorPredicate) -> Bool = { _ in true }

    /// Neutral entry point for host-supplied block actions. Menus identify an
    /// action by the same stable id returned from `EditorHost.blockActions`.
    public var performBlockAction: (String) -> Void = { _ in }
    public var canPerformBlockAction: (String) -> Bool = { _ in false }

    /// The live text block, if this editor is in edit mode. Voice-recording
    /// hosts capture this when recording starts so later transcription cannot
    /// be diverted by a page-level destination such as a microphone heading.
    /// Calling it also remembers that block's caret, which `insertText` uses
    /// if editing has ended by the time the text arrives.
    public var activeEditingBlock: () -> BlockID? = { nil }

    /// Insert plain text into a block previously returned by
    /// `activeEditingBlock`. Returns false only when that block no longer
    /// exists. If it is still the live editor, insertion happens at its caret;
    /// otherwise at the caret remembered by `activeEditingBlock`.
    public var insertText: (_ text: String, _ target: BlockID) -> Bool = { _, _ in false }

    /// Preview text at the caret of a block previously returned by
    /// `activeEditingBlock`, such as a live transcript while recording. The
    /// preview shows in the text like an input method's composition but is
    /// not part of the block; each call replaces it, empty text removes it,
    /// and `insertText` replaces it with the final text. Returns false when
    /// that block is no longer the live editor.
    public var previewText: (_ text: String, _ target: BlockID) -> Bool = { _, _ in false }

    /// Move editor-originated blocks into a host document drop target. This
    /// keeps out-of-editor surfaces such as a consumer sidebar on the same
    /// durable append-then-remove path as document-link rows in the editor.
    public var moveDraggedBlocks: (_ ids: [BlockID], _ destination: DocumentReference) -> Void = { _, _ in }

    public init() {}
}

/// Every void-returning command exposed to the menu bar. New shortcuts add a
/// case here, a switch arm in `EditorView.wireEditorCommands()`, and the host's
/// menu surface — three touch-points, all compile-checked.
///
/// Some cases are nav-mode only (page-focused, no editor mounted) — they're
/// dispatched both from the menu bar and from `EditorView.handleNavKeyPress`'s
/// binding table. They no-op safely when fired in edit mode.
public enum EditorAction: Sendable, Equatable {
    // Surfaces from the menu bar AND nav-mode keyboard. Same in both contexts.
    case openBlockActionMenu
    case openMoveTo
    case toggleLinkOrDocument
    case toggleInlineMark(InlineMark)
    case indent
    case outdent
    case newBlockBelow
    case moveBlockUp
    case moveBlockDown
    case foldAllHeadings
    case unfoldAllHeadings
    case findInPage
    case filterThroughCommand

    // Nav-mode keyboard only (the menu bar uses the system equivalents directly).
    case copySelection
    case pasteFromPasteboard
    case cutSelection
    case deleteSelection
    case escape
    case navigateBack
    case moveCursor(delta: Int)
    case extendSelection(delta: Int)
    case selectAll
    case enterEditOrOpenDocument
    case navRightArrow
    case navLeftArrow
}

/// Predicates the menu uses to gray out items when the action wouldn't apply
/// (e.g. Indent on the first child of the document root).
public enum EditorPredicate: Sendable {
    case canIndent
    case canOutdent
    case canMoveBlockUp
    case canMoveBlockDown
    case canFoldAllHeadings
    case canUnfoldAllHeadings
    case canFilterThroughCommand
}

struct EditorCommandsFocusKey: FocusedValueKey {
    typealias Value = EditorCommands
}

extension FocusedValues {
    public var editorCommands: EditorCommands? {
        get { self[EditorCommandsFocusKey.self] }
        set { self[EditorCommandsFocusKey.self] = newValue }
    }
}
