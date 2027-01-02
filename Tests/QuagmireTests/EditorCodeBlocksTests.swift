import SwiftUI
import Testing
@testable import Quagmire

@MainActor @Suite("Host-drawn code blocks")
struct EditorCodeBlocksTests {
    @Test func theHostDrawsOnlyTheCodeBlocksItAnswersFor() {
        let view = Block.code(source: "<Text>Hi</Text>", language: "view")
        let other = Block.code(source: "let x = 1", language: "swift")
        let quote = Block.quote(text: AttributedString("view"))
        let document = Document(id: DocumentID("code"), children: [view, other, quote])
        let plain = EditorView(document: document, state: EditorState(), host: CodeHost())
        #expect(plain.codeDrawing(for: view) == nil)
        #expect(plain.codeHighlight("x", "view") == nil)

        var asked: [BlockID] = []
        let editor = plain.codeBlocks(highlight: { source, language in
            language == "view" ? AttributedString(source) : nil
        }, drawing: { block in
            asked.append(block.id)
            guard case .code(_, "view") = block.kind else { return nil }
            return AnyView(Text("Drawn"))
        })
        #expect(editor.codeDrawing(for: view) != nil)
        #expect(editor.codeDrawing(for: other) == nil)
        #expect(editor.codeDrawing(for: quote) == nil)
        // Only code blocks are offered to the host.
        #expect(asked == [view.id, other.id])
        #expect(editor.codeHighlight("x", "view") == AttributedString("x"))
        #expect(document.children == [view, other, quote])
    }

    @Test func onlyADrawnBlockHasAControl() {
        let view = Block.code(source: "<Text>Hi</Text>", language: "view")
        let other = Block.code(source: "let x = 1", language: "swift")
        let document = Document(id: DocumentID("code"), children: [view, other])
        let editor = EditorView(document: document, state: EditorState(), host: CodeHost()).codeBlocks(drawing: { block in
            guard case .code(_, "view") = block.kind else { return nil }
            return AnyView(Text("Drawn"))
        }, control: { _ in AnyView(Text("Source")) })
        #expect(editor.codeControl(for: view) != nil)
        #expect(editor.codeControl(for: other) == nil)
        #expect(editor.laneMarkers(at: view.id) != nil && editor.laneMarkers(at: other.id) == nil)
    }
}

@MainActor private final class CodeHost: EditorHostDefaults {
    func persistCommit(changes: [DocumentChange], in document: Document) {}
    func flush(_ document: Document) async {}
}
