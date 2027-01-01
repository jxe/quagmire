import SwiftUI

public extension EditorView {
    /// How this editor draws code blocks. The stored block stays code either way.
    ///
    /// - Parameters:
    ///   - highlight: A block's source, colored for its language; nil leaves it plain. The
    ///     text must be the source itself. It runs when the row draws, so keep it quick.
    ///   - drawing: A host view drawn in place of the source, such as what a live query
    ///     answers; nil draws the source. It may hold controls, and observes its own state:
    ///     the row is made again only when its block changes, or this starts or stops
    ///     answering a view for it.
    func codeBlocks(
        highlight: @escaping @MainActor (_ source: String, _ language: String?) -> AttributedString? = { _, _ in nil },
        drawing: @escaping @MainActor (Block) -> AnyView? = { _ in nil }
    ) -> Self {
        var copy = self
        copy.codeHighlight = highlight
        copy.codeDrawing = drawing
        return copy
    }
}

extension EditorView {
    /// The host's view for a code block; nil for any other kind of block.
    func codeDrawing(for block: Block) -> AnyView? {
        guard case .code = block.kind else { return nil }
        return codeDrawing(block)
    }
}
