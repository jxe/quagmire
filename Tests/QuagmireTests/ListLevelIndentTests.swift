import Foundation
import SwiftUI
import Testing
@testable import Quagmire

/// Tab / Shift-Tab across list levels: a moved bullet or numbered item joins
/// the list it lands in, and an outdented list item keeps the items that
/// followed it below it (as its children), the way the same edit reads in
/// Markdown.
@MainActor
@Suite("List levels on indent and outdent")
struct ListLevelIndentTests {
    private func t(_ s: String) -> AttributedString { AttributedString(s) }

    private func editor(_ doc: Document) -> EditorView {
        let editor = EditorView(document: doc, state: EditorState(), host: ListLevelTestHost())
        editor.installUndoApply()
        return editor
    }

    private func isNumbered(_ block: Block?) -> Bool {
        if case .numbered = block?.kind { return true }
        return false
    }

    private func isBullet(_ block: Block?) -> Bool {
        if case .bullet = block?.kind { return true }
        return false
    }

    // MARK: Outdent joins the outer list

    @Test func outdentedBulletUnderNumberedItemBecomesNextNumber() {
        // 1. foo
        //    - bar
        let bar = Block.bullet(text: t("bar"))
        let foo = Block.numbered(text: t("foo"), children: [bar])
        let doc = Document(id: DocumentID("t"), children: [foo])

        #expect(doc.outdent(bar.id))

        #expect(doc.children.map(\.id) == [foo.id, bar.id])
        #expect(isNumbered(doc.find(bar.id)))
        #expect(doc.find(bar.id)?.text == t("bar"))
        #expect(NumberingContext.compute(doc.children)[bar.id] == 2)
    }

    @Test func shiftTabWhileEditingOutdentsIntoNumberedList() {
        let bar = Block.bullet(text: t("bar"))
        let foo = Block.numbered(text: t("foo"), children: [bar])
        let next = Block.numbered(text: t("next"))
        let doc = Document(id: DocumentID("t"), children: [foo, next])

        #expect(editor(doc).changeIndent(bar.id, by: -1) == .handled)

        #expect(doc.children.map(\.id) == [foo.id, bar.id, next.id])
        #expect(isNumbered(doc.find(bar.id)))
        let numbers = NumberingContext.compute(doc.children)
        #expect(numbers[bar.id] == 2)
        #expect(numbers[next.id] == 3)
    }

    @Test func outdentedSelectionOfBulletsBecomesNumbered() {
        let a = Block.bullet(text: t("a"))
        let b = Block.bullet(text: t("b"))
        let foo = Block.numbered(text: t("foo"), children: [a, b])
        let doc = Document(id: DocumentID("t"), children: [foo])

        #expect(editor(doc).indentBlocks([a.id, b.id], by: -1))

        #expect(doc.children.map(\.id) == [foo.id, a.id, b.id])
        #expect(isNumbered(doc.find(a.id)))
        #expect(isNumbered(doc.find(b.id)))
    }

    @Test func outdentedNumberedItemUnderBulletBecomesBullet() {
        // - foo
        //   1. bar
        let bar = Block.numbered(text: t("bar"))
        let foo = Block.bullet(text: t("foo"), children: [bar])
        let doc = Document(id: DocumentID("t"), children: [foo])

        #expect(doc.outdent(bar.id))

        #expect(isBullet(doc.find(bar.id)))
    }

    @Test func outdentJoinsTheListAfterWhenNothingListLikeIsBefore() {
        // ▸ toggle
        //   - a
        // 1. next
        let a = Block.bullet(text: t("a"))
        let toggle = Block.toggle(title: t("toggle"), children: [a])
        let next = Block.numbered(text: t("next"))
        let doc = Document(id: DocumentID("t"), children: [toggle, next])

        #expect(doc.outdent(a.id))

        #expect(doc.children.map(\.id) == [toggle.id, a.id, next.id])
        #expect(isNumbered(doc.find(a.id)))
    }

    @Test func outdentedTodoStaysATodo() {
        let task = Block.todo(text: t("task"), done: false)
        let foo = Block.numbered(text: t("foo"), children: [task])
        let doc = Document(id: DocumentID("t"), children: [foo])

        #expect(doc.outdent(task.id))

        guard case .todo = doc.find(task.id)?.kind else {
            Issue.record("expected a to-do")
            return
        }
    }

    // MARK: Outdent keeps reading order

    @Test func outdentingAMiddleItemTakesTheFollowingItemsAlong() {
        // 1. foo
        //    - a
        //    - b      ← Shift-Tab
        //    - c
        // gives
        // 1. foo
        //    - a
        // 2. b
        //    - c
        let a = Block.bullet(text: t("a"))
        let b = Block.bullet(text: t("b"))
        let c = Block.bullet(text: t("c"))
        let foo = Block.numbered(text: t("foo"), children: [a, b, c])
        let doc = Document(id: DocumentID("t"), children: [foo])

        #expect(editor(doc).changeIndent(b.id, by: -1) == .handled)

        #expect(doc.children.map(\.id) == [foo.id, b.id])
        #expect(doc.find(foo.id)?.children.map(\.id) == [a.id])
        #expect(doc.find(b.id)?.children.map(\.id) == [c.id])
        #expect(isNumbered(doc.find(b.id)))
        #expect(isBullet(doc.find(c.id)))
    }

    @Test func followersGoAfterTheOutdentedItemsOwnChildren() {
        let child = Block.bullet(text: t("child"))
        let b = Block.bullet(text: t("b"), children: [child])
        let c = Block.bullet(text: t("c"))
        let foo = Block.bullet(text: t("foo"), children: [b, c])
        let doc = Document(id: DocumentID("t"), children: [foo])

        #expect(doc.outdent(b.id))

        #expect(doc.find(b.id)?.children.map(\.id) == [child.id, c.id])
        #expect(doc.find(foo.id)?.children.isEmpty == true)
    }

    @Test func outdentFromAToggleLeavesTheToggleBodyAlone() {
        let a = Block.bullet(text: t("a"))
        let b = Block.bullet(text: t("b"))
        let toggle = Block.toggle(title: t("toggle"), children: [a, b])
        let doc = Document(id: DocumentID("t"), children: [toggle])

        #expect(doc.outdent(a.id))

        #expect(doc.find(toggle.id)?.children.map(\.id) == [b.id])
        #expect(doc.find(a.id)?.children.isEmpty == true)
    }

    // MARK: Indent joins the inner list

    @Test func indentedNumberedItemJoinsBulletSublist() {
        // 1. foo
        //    - a
        // 2. bar   ← Tab
        let a = Block.bullet(text: t("a"))
        let foo = Block.numbered(text: t("foo"), children: [a])
        let bar = Block.numbered(text: t("bar"))
        let doc = Document(id: DocumentID("t"), children: [foo, bar])

        #expect(editor(doc).changeIndent(bar.id, by: 1) == .handled)

        #expect(doc.find(foo.id)?.children.map(\.id) == [a.id, bar.id])
        #expect(isBullet(doc.find(bar.id)))
    }

    @Test func indentIntoAnEmptyItemKeepsTheKind() {
        let foo = Block.numbered(text: t("foo"))
        let bar = Block.numbered(text: t("bar"))
        let doc = Document(id: DocumentID("t"), children: [foo, bar])

        #expect(doc.indent(bar.id))

        #expect(isNumbered(doc.find(bar.id)))
        #expect(NumberingContext.compute(doc.children)[bar.id] == 1)
    }

    @Test func indentThenOutdentRoundTripsTheKind() {
        let a = Block.bullet(text: t("a"))
        let foo = Block.numbered(text: t("foo"), children: [a])
        let bar = Block.numbered(text: t("bar"))
        let doc = Document(id: DocumentID("t"), children: [foo, bar])
        let editor = editor(doc)

        #expect(editor.changeIndent(bar.id, by: 1) == .handled)
        #expect(isBullet(doc.find(bar.id)))
        #expect(editor.changeIndent(bar.id, by: -1) == .handled)

        #expect(doc.children.map(\.id) == [foo.id, bar.id])
        #expect(isNumbered(doc.find(bar.id)))
    }

    // MARK: Return / Backspace on an empty nested item

    @Test func returnOnEmptyNestedBulletContinuesTheNumberedList() {
        let a = Block.bullet(text: t("a"))
        let empty = Block.bullet(text: t(""))
        let foo = Block.numbered(text: t("foo"), children: [a, empty])
        let doc = Document(id: DocumentID("t"), children: [foo])

        #expect(editor(doc).splitBlock(empty.id, selectionStart: 0, selectionEnd: 0) == .handled)

        #expect(doc.children.map(\.id) == [foo.id, empty.id])
        #expect(isNumbered(doc.find(empty.id)))
        #expect(NumberingContext.compute(doc.children)[empty.id] == 2)
    }

    // MARK: Undo

    @Test func undoRestoresTheKind() {
        let bar = Block.bullet(text: t("bar"))
        let foo = Block.numbered(text: t("foo"), children: [bar])
        let doc = Document(id: DocumentID("t"), children: [foo])
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        doc.undoManager = undoManager

        doc.transaction(name: "outdent") {
            doc.outdent(bar.id)
        }
        #expect(isNumbered(doc.find(bar.id)))

        undoManager.undo()
        #expect(doc.find(foo.id)?.children.map(\.id) == [bar.id])
        #expect(isBullet(doc.find(bar.id)))
    }
}

@MainActor
private final class ListLevelTestHost: EditorHostDefaults {
    func suggestDocuments(_ query: String, in document: Document) -> [MentionItem] { [] }
    func openDocument(_ reference: DocumentReference) {}
    func lookupDocument(_ reference: DocumentReference) -> DocumentLookup { .present(title: nil) }
    func resolveReference(from url: URL, in document: Document) -> DocumentReference? { nil }
    func linkURL(for reference: DocumentReference, in document: Document) -> URL? { URL(string: reference.rawValue) }
    func createDocument(title: String, requestedReference: DocumentReference?, initialContent: [Block]?) async -> DocumentReference? { nil }
    func loadDocumentBlocks(_ reference: DocumentReference) async -> [Block]? { nil }
    func inlineAndRetireDocument(_ reference: DocumentReference, parent: Document) async -> Bool { true }
    func appendToDocument(_ reference: DocumentReference, _ blocks: [Block]) async -> Bool { true }
    func moveDestination(for blockIDs: [BlockID], candidates: [InDocMoveTarget]) async -> MoveDestination? { nil }
    func navigateBack() {}
    func persistCommit(changes: [DocumentChange], in document: Document) {}
    func flush(_ document: Document) async {}
    func serializeBlocksForPasteboard(_ blocks: [Block]) -> String { "" }
    func parseBlocksFromPasteboard(_ string: String) -> [Block]? { nil }
    func saveImages(_ items: [PastedImage], in document: Document) async -> [String] { [] }
    func linkPreview(for url: URL) async -> LinkPreview? { nil }
    func imageResource(for source: String, in document: Document) async -> EditorImageResource? { nil }
}
