import Foundation
import Testing
@testable import Quagmire

@Suite("Dictated list commands")
struct DictatedItemsTests {
    private func split(_ transcript: String) -> [String] {
        DictatedItems.split(transcript).map { String(repeating: "  ", count: $0.level) + $0.text }
    }

    @Test func noCommandIsOneItem() {
        #expect(split("  I went to the store and bought milk. ") == ["I went to the store and bought milk."])
        #expect(split("   ").isEmpty)
    }

    @Test func nextItemMakesSiblings() {
        #expect(split("Buy milk. Next item. Call mom, next item, water the plants.")
            == ["Buy milk.", "Call mom", "Water the plants."])
    }

    @Test func indentedAndOut() {
        #expect(split("9 to 11, next item indented, feel the loneliness. Next item out. 11 to 1, next item, indented, lunch.")
            == ["9 to 11", "  Feel the loneliness.", "11 to 1", "  Lunch."])
    }

    @Test func modifierSpellings() {
        #expect(split("A. Next item indent. B. Next item outdented. C.") == ["A.", "  B.", "C."])
        #expect(split("A. Next item, indent it. B.") == ["A.", "  B."])
    }

    @Test func levelsAreClamped() {
        // Out below the start stays at the start; indents never skip a level.
        #expect(split("A. Next item out. B.") == ["A.", "B."])
        #expect(split("Next item indented. A. Next item indented. B. Next item indented. C.")
            == ["A.", "  B.", "    C."])
    }

    @Test func commandsAtTheEdgesLeaveNoEmptyItems() {
        #expect(split("Next item. A. Next item.") == ["A."])
        #expect(split("A, next item") == ["A"])
    }

    @Test func phrasesInsideSentencesStayText() {
        #expect(split("The next item on my list is bread.") == ["The next item on my list is bread."])
        #expect(split("I forgot the next item.") == ["I forgot the next item."])
        #expect(split("Next item is bread, then eggs.") == ["Next item is bread, then eggs."])
        #expect(split("The next item's price went up.") == ["The next item's price went up."])
    }

    @Test func unpunctuatedCommandsMidFlowSplit() {
        // How the live recognizer usually writes a command spoken without
        // a pause: no punctuation around it.
        #expect(split("Buy milk next item call mom") == ["Buy milk", "Call mom"])
        #expect(split("Groceries next item indented eggs next item bread next item out laundry")
            == ["Groceries", "  Eggs", "  Bread", "Laundry"])
        #expect(split("Buy milk Next item call mom.") == ["Buy milk", "Call mom."])
        #expect(split("Buy milk. Next, item call mom.") == ["Buy milk.", "Call mom."])
        #expect(split("Ask Sam to call her next item do that") == ["Ask Sam to call her", "Do that"])
        #expect(split("Eggs next item out of office note") == ["Eggs", "Out of office note"])
        #expect(split("Eggs. Next item. Indented. Yolks.") == ["Eggs.", "  Yolks."])
        #expect(split("Our agenda next item is bread") == ["Our agenda next item is bread"])
    }

    @Test func realRecognizerRevisionsKeepTheSplit() {
        // Live DictationTranscriber results (livePreset, contextual strings)
        // for synthesized speech: the comma it first puts before "next item"
        // disappears once more speech follows, and the final has none.
        let live = { (t: String) in DictatedItems.split(t, keepingOpenItem: true).count }
        #expect(live("Buy milk, next item") == 2)
        #expect(live("Buy milk next item call") == 2)
        #expect(live("Buy milk next item call mom about the weekend next item indented ask about dinner next time") == 3)
        #expect(split("Buy milk next item call mom about the weekend next item indented ask about dinner next item out water the plants")
            == ["Buy milk", "Call mom about the weekend", "  Ask about dinner", "Water the plants"])
    }

    @Test func itemsAreCapitalized() {
        #expect(split("first thing. next item. second thing") == ["First thing.", "Second thing"])
    }

    @Test func blocksNestAndKeepTheInsertedBlock() {
        let inserted = Block.paragraph()
        let items = DictatedItems.split("A. Next item indented. B. Next item out. C.")
        let blocks = DictatedItems.blocks(for: items, replacing: inserted)

        #expect(blocks.count == 2)
        #expect(blocks[0].id == inserted.id)
        guard case .bullet = blocks[0].kind else { Issue.record("expected a bullet"); return }
        #expect(String(blocks[0].text.characters) == "A.")
        #expect(blocks[0].children.map { String($0.text.characters) } == ["B."])
        #expect(String(blocks[1].text.characters) == "C.")
    }

    @Test func numberedAndHeadingKinds() {
        let numbered = DictatedItems.blocks(
            for: DictatedItems.split("A. Next item. B."),
            replacing: .numbered(text: AttributedString())
        )
        #expect(numbered.allSatisfy { if case .numbered = $0.kind { true } else { false } })

        let heading = Block.heading(level: .h1, text: AttributedString())
        let sections = DictatedItems.blocks(
            for: DictatedItems.split("Monday. Next item. Gym. Next item indented. Legs."),
            replacing: heading
        )
        #expect(sections.count == 1)
        #expect(sections[0].id == heading.id)
        #expect(String(sections[0].text.characters) == "Monday.")
        #expect(sections[0].children.map { String($0.text.characters) } == ["Gym."])
        #expect(sections[0].children[0].children.map { String($0.text.characters) } == ["Legs."])
    }

    @Test func liveTranscriptShowsTheOpenItem() {
        let live = { (t: String) in
            DictatedItems.split(t, keepingOpenItem: true).map { String(repeating: "  ", count: $0.level) + $0.text }
        }
        #expect(live("Buy milk. Next item") == ["Buy milk.", ""])
        #expect(live("Buy milk. Next item indented.") == ["Buy milk.", "  "])
        #expect(live("Buy milk. Next item, call") == ["Buy milk.", "Call"])
        #expect(live("Next item") == [])
        #expect(split("Buy milk. Next item") == ["Buy milk."])
    }

    @Test func previewRowsFollowTheNesting() {
        let rows = DictatedItems.rows(
            for: DictatedItems.split("A. Next item indented. B. Next item out. C."),
            replacing: .bullet(text: AttributedString())
        )
        #expect(rows.map { "\($0.level):\(String($0.block.text.characters))" } == ["0:A.", "1:B.", "0:C."])
    }

    @Test func previewShowsOneLinePerItem() {
        #expect(DictatedItems.preview("A. Next item indented. B. Next item out. C.") == "A.\n    B.\nC.")
        #expect(DictatedItems.preview("just talking") == "just talking")
    }
}
