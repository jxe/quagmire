import Foundation
import SwiftUI
import Testing
@testable import Quagmire

/// Cmd+Return's new paragraph takes the indent of the line that follows.
@MainActor
@Suite("Cmd+Return new block indent")
struct NewBlockBelowIndentTests {
    private func editor(_ doc: Document) -> EditorView {
        let editor = EditorView(document: doc, state: EditorState(), host: TestHost())
        editor.installUndoApply()
        return editor
    }

    @Test func lastNestedItemClimbsToFollowingLinesIndent() {
        let nested = Block.bullet(text: AttributedString("brainstorm"))
        let parent = Block.bullet(text: AttributedString("Build up"), children: [nested])
        let next = Block.bullet(text: AttributedString("Alanna"))
        let doc = Document(id: DocumentID("test"), children: [parent, next])

        #expect(editor(doc).insertEmptySiblingAfter(nested.id))

        #expect(doc.children.count == 3)
        #expect(doc.children[0].id == parent.id)
        #expect(doc.children[0].children.map(\.id) == [nested.id])
        #expect(doc.children[2].id == next.id)
        guard case .paragraph = doc.children[1].kind else {
            Issue.record("expected a paragraph"); return
        }
    }

    @Test func climbsSeveralLevelsToTheFollowingLine() {
        let deep = Block.bullet(text: AttributedString("deep"))
        let mid = Block.bullet(text: AttributedString("mid"), children: [deep])
        let top = Block.bullet(text: AttributedString("top"), children: [mid])
        let next = Block.paragraph(text: AttributedString("next"))
        let doc = Document(id: DocumentID("test"), children: [top, next])

        #expect(editor(doc).insertEmptySiblingAfter(deep.id))

        #expect(doc.children.count == 3)
        #expect(doc.children[0].id == top.id)
        #expect(doc.children[2].id == next.id)
    }

    @Test func middleItemStaysAtItsOwnIndent() {
        let a = Block.bullet(text: AttributedString("a"))
        let b = Block.bullet(text: AttributedString("b"))
        let parent = Block.bullet(text: AttributedString("parent"), children: [a, b])
        let doc = Document(id: DocumentID("test"), children: [parent])

        #expect(editor(doc).insertEmptySiblingAfter(a.id))

        #expect(doc.children.count == 1)
        #expect(doc.children[0].children.count == 3)
        #expect(doc.children[0].children[0].id == a.id)
        #expect(doc.children[0].children[2].id == b.id)
    }

    @Test func endOfDocumentStaysNested() {
        let nested = Block.bullet(text: AttributedString("nested"))
        let parent = Block.bullet(text: AttributedString("parent"), children: [nested])
        let doc = Document(id: DocumentID("test"), children: [parent])

        #expect(editor(doc).insertEmptySiblingAfter(nested.id))

        #expect(doc.children.count == 1)
        #expect(doc.children[0].children.count == 2)
        #expect(doc.children[0].children[0].id == nested.id)
    }

    @Test func stopsAtTheHeadingsBodyLevel() {
        let nested = Block.bullet(text: AttributedString("nested"))
        let item = Block.bullet(text: AttributedString("item"), children: [nested])
        let first = Block.heading(level: 1, text: AttributedString("One"), children: [item])
        let second = Block.heading(level: 1, text: AttributedString("Two"))
        let doc = Document(id: DocumentID("test"), children: [first, second])

        #expect(editor(doc).insertEmptySiblingAfter(nested.id))

        #expect(doc.children.map(\.id) == [first.id, second.id])
        #expect(doc.children[0].children.count == 2)
        #expect(doc.children[0].children[0].id == item.id)
        #expect(doc.children[0].children[0].children.map(\.id) == [nested.id])
    }
}
