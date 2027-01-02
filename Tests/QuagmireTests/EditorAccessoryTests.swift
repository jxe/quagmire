import Foundation
import SwiftUI
import Testing
@testable import Quagmire

@MainActor @Suite("Editor accessories")
struct EditorAccessoryTests {
    private func accessory(_ id: String, _ anchor: EditorAccessoryAnchor) -> EditorAccessory {
        .init(id: id, anchor: anchor, accessibilityLabel: id, isExpanded: .constant(true), marker: { Text("Alternative") }, detail: { Text("Details") })
    }

    @Test func missingAndDuplicateAnchorsFailClosedWithoutChangingTheDocument() {
        let block = Block.paragraph(text: AttributedString("Unchanged source"))
        let document = Document(id: DocumentID("accessories"), children: [block])
        let state = EditorState(); state.setCursor(block.id)
        let absent = Block.paragraph(text: AttributedString()).id
        let editor = EditorView(document: document, state: state, host: AccessoryHost()).accessories([
            accessory("valid", .block(block.id)), accessory("missing", .block(absent)),
            accessory("duplicate", .document), accessory("duplicate", .block(block.id))
        ])
        #expect(editor.missingAccessoryIDs == ["duplicate", "missing"])
        #expect(editor.accessories(at: .document).isEmpty)
        #expect(editor.accessories(at: .block(block.id)).map(\.id) == ["valid"])
        #expect(document.children == [block])
        #expect(state.cursor == block.id)
        #expect(state.editingBlock == nil)
        #expect(document.undoManager?.canUndo != true)
        #expect(EditorAccessoryReveal("valid") != EditorAccessoryReveal("valid"))
    }

    @Test func expandedPanelsShiftRowsButNeverBecomeDocumentHitTargets() {
        let cache = RowSurfaceLayoutCache<String>()
        cache.updateOrder(["a", "b"])
        cache.contentOriginY = 100; cache.contentWidth = 300
        cache.setHeight(30, for: "a"); cache.setHeight(40, for: "b")
        cache.setHeaderHeight(60); cache.setAccessoryHeight(200, for: "a")
        #expect(cache.frame(of: "a")?.height == 30)
        #expect(cache.frame(of: "b")?.minY == 390)
        #expect(cache.blockIDAtY(150) == nil)
        #expect(cache.blockIDAtY(200) == nil)
        #expect(cache.isAccessoryAtY(150))
        #expect(cache.isAccessoryAtY(200))
        #expect(!cache.isAccessoryAtY(400))
        #expect(cache.blockIDAtY(400) == "b")
        // Collapse must clear even a panel whose lazy row has left the screen.
        cache.retainAccessoryHeights(for: [])
        #expect(cache.frame(of: "b")?.minY == 190)
        cache.setHeaderHeight(0)
        #expect(cache.frame(of: "a")?.minY == 100)
        #expect(cache.frame(of: "b")?.minY == 130)
    }

    @Test func contentBelowTheTitleGoesOnlyThereAndIsNoPartOfTheDocument() {
        let title = Block.heading(level: 1, text: AttributedString("Title")), first = Block.paragraph(text: AttributedString("First"))
        let document = Document(id: DocumentID("below-title"), children: [title, first])
        let editor = EditorView(document: document, state: EditorState(), host: AccessoryHost())
        #expect(editor.contentBelow(title.id) == nil)
        let drawn = editor.belowTitle { Text("Likes") }
        #expect(drawn.contentBelow(title.id) != nil && drawn.contentBelow(first.id) == nil)
        #expect(document.children == [title, first])

        let untitled = Document(id: DocumentID("untitled"), children: [first])
        #expect(EditorView(document: untitled, state: EditorState(), host: AccessoryHost()).belowTitle { Text("Likes") }.contentBelow(first.id) == nil)
    }

    @Test func aPageWithContentBelowItsTitleOpensWithoutACaret() {
        let title = Block.heading(level: 1, text: AttributedString("Title"))
        let document = Document(id: DocumentID("title-only"), children: [title]), state = EditorState()
        EditorView(document: document, state: state, host: AccessoryHost()).belowTitle { Text("Likes") }.startTypingInTitleOnlyPage()
        #expect(state.editingBlock == nil && document.children == [title])
    }

    @Test func aTapBelowATitleBeingEditedStartsTheText() {
        func caretStaysInTitle(contentBelow: Bool) -> Bool {
            let title = Block.heading(level: 1, text: AttributedString("Title"))
            let document = Document(id: DocumentID("tapped"), children: [title]), state = EditorState()
            let plain = EditorView(document: document, state: state, host: AccessoryHost())
            let editor = contentBelow ? plain.belowTitle { Text("Likes") } : plain
            editor.transferFocus(to: .editor(title.id, initialCursor: nil))
            editor.handleTapBelowRows(at: CGPoint(x: 10, y: 500))
            return state.editingBlock == title.id
        }
        #expect(!caretStaysInTitle(contentBelow: true) && caretStaysInTitle(contentBelow: false))
    }

    @Test func backspaceKeepsATitleWithContentBelowItApart() {
        let title = Block.heading(level: 1, text: AttributedString("")), first = Block.paragraph(text: AttributedString("Text"))
        let document = Document(id: DocumentID("kept-title"), children: [title, first])
        let editor = EditorView(document: document, state: EditorState(), host: AccessoryHost()).belowTitle { Text("Likes") }
        #expect(editor.deleteEmptyBlock(title.id) == .handled && editor.deleteEmptyBlock(first.id) == .handled)
        #expect(document.children == [title, first])
    }

    @Test func externalUndoDoesNotConsumeDocumentHistory() {
        let controller = DocumentUndoController()
        var routed: [Bool] = []
        controller.routeExternalUndo = { routed.append($0); return true }
        controller.undo(); controller.redo()
        #expect(routed == [false, true])
    }
}

@MainActor private final class AccessoryHost: EditorHostDefaults {
    func persistCommit(changes: [DocumentChange], in document: Document) {}
    func flush(_ document: Document) async {}
}
