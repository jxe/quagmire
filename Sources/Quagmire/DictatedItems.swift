import Foundation

/// Spoken list commands in a dictated transcript.
///
/// "next item" ends the current item and starts a sibling, "next item
/// indented" (or "indent") starts one a level deeper, and "next item out"
/// (or "outdented") one a level shallower. A transcript without a command
/// is one item, so dictated paragraphs stay whole.
///
/// The recognizer seldom punctuates around a command spoken mid-flow
/// ("buy milk next item call mom"), so no pause is needed. "next item"
/// stays text only when it reads as part of a sentence: after a word like
/// "the" or "my", or before one like "is" or "on", with no pause between
/// ("the next item on my list is…", "next item is bread").
public enum DictatedItems {
    public struct Item: Equatable, Sendable {
        /// Levels below the first item; never negative, and never more than
        /// one deeper than the item before.
        public var level: Int
        public var text: String

        public init(level: Int, text: String) {
            self.level = level
            self.text = text
        }
    }

    enum Command: Equatable {
        case sibling, indent, outdent
    }

    /// The items in `transcript`, in order. Command phrases are removed.
    /// Returns one item holding the trimmed transcript when it has no
    /// commands (or nothing at all when it is blank).
    ///
    /// `keepingOpenItem` is for a transcript still being spoken: a command
    /// at its very end leaves an empty item there, so the new item shows as
    /// soon as the command is said.
    public static func split(_ transcript: String, keepingOpenItem: Bool = false) -> [Item] {
        let commands = commandMatches(in: transcript)
        guard !commands.isEmpty else {
            let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [Item(level: 0, text: text)]
        }

        var items: [Item] = []
        var level = 0
        var cursor = transcript.startIndex
        var pendingLevel = 0
        for (range, command) in commands {
            appendItem(transcript[cursor..<range.lowerBound], level: pendingLevel, to: &items)
            level = items.last?.level ?? 0
            switch command {
            case .sibling: pendingLevel = level
            case .indent: pendingLevel = items.isEmpty ? 0 : level + 1
            case .outdent: pendingLevel = max(0, level - 1)
            }
            cursor = range.upperBound
        }
        let rest = transcript[cursor...]
        if keepingOpenItem, !items.isEmpty, tidy(rest).isEmpty {
            items.append(Item(level: min(pendingLevel, items[items.count - 1].level + 1), text: ""))
        } else {
            appendItem(rest, level: pendingLevel, to: &items)
        }
        return items
    }

    /// A live transcript as it will land: one line per item, indented by
    /// level, so the split shows while recording. Unchanged without commands.
    public static func preview(_ transcript: String) -> String {
        let items = split(transcript)
        guard items.count > 1 else { return transcript }
        return items.map { String(repeating: "    ", count: $0.level) + $0.text }
            .joined(separator: "\n")
    }

    /// Whether `transcript` holds at least one command.
    public static func hasCommands(_ transcript: String) -> Bool {
        !commandMatches(in: transcript).isEmpty
    }

    /// The phrases to give a recognizer as hints, so it hears the commands
    /// as words rather than near misses.
    public static let spokenPhrases = [
        "next item", "next item indented", "next item out", "next item outdented",
    ]

    /// The blocks that replace `inserted` (an empty block a dictation was
    /// aimed at) when the transcript held commands. Items take the inserted
    /// block's list kind; a paragraph or quote becomes bullets, and a
    /// heading keeps the first item and holds the rest as bullets under it.
    /// The first block keeps `inserted`'s id.
    public static func blocks(for items: [Item], replacing inserted: Block) -> [Block] {
        guard let first = items.first else { return [inserted] }
        let make: (String, BlockID) -> Block
        switch inserted.kind {
        case .numbered: make = { .numbered(text: AttributedString($0), id: $1) }
        case .todo: make = { .todo(text: AttributedString($0), done: false, id: $1) }
        default: make = { .bullet(text: AttributedString($0), id: $1) }
        }

        if case .heading = inserted.kind {
            var heading = inserted.withText(AttributedString(first.text))
            heading.children += nest(items.dropFirst(), make: make)
            return [heading]
        }
        var tops = nest(items[...], make: make)
        let children = tops[0].children
        tops[0] = make(first.text, inserted.id)
        tops[0].children = children + inserted.children
        return tops
    }

    /// `blocks(for:replacing:)` in reading order, each with its depth below
    /// the first: what a live preview draws before the blocks exist.
    public static func rows(for items: [Item], replacing inserted: Block) -> [(block: Block, level: Int)] {
        var rows: [(block: Block, level: Int)] = []
        func walk(_ blocks: [Block], level: Int) {
            for block in blocks {
                rows.append((block, level))
                walk(block.children, level: level + 1)
            }
        }
        walk(blocks(for: items, replacing: inserted), level: 0)
        return rows
    }

    /// Each item becomes a block, and the deeper items right after it become
    /// its children.
    private static func nest(
        _ items: ArraySlice<Item>,
        make: (String, BlockID) -> Block
    ) -> [Block] {
        var blocks: [Block] = []
        var index = items.startIndex
        while index < items.endIndex {
            let item = items[index]
            var end = items.index(after: index)
            while end < items.endIndex, items[end].level > item.level { end = items.index(after: end) }
            var block = make(item.text, BlockID())
            block.children = nest(items[items.index(after: index)..<end], make: make)
            blocks.append(block)
            index = end
        }
        return blocks
    }

    // MARK: - Matching

    private static let commandPattern = try! NSRegularExpression(
        pattern: #"\bnext[\s,-]+item\b(?:[,.]?\s+(indented|indent(?:\s+it)?|in\s+dented|outdented|outdent|out(?!\s+of\b))\b)?[.,;:!?…]*"#,
        options: [.caseInsensitive]
    )

    /// Words that make "next item" part of a sentence ("the next item").
    /// Words that also end an item ("call her", "do that") are left out.
    private static let attachingWords: Set<String> = [
        "the", "a", "an", "my", "your", "our", "their", "its", "each", "every",
    ]

    /// Words that continue "next item" as a noun phrase ("next item is").
    private static let continuingWords: Set<String> = [
        "is", "was", "are", "were", "will", "which", "would", "should", "could", "can", "must",
        "on", "of", "for", "that", "to", "from", "here", "there", "please",
    ]

    private static let boundaryCharacters = CharacterSet(charactersIn: ".,;:!?…—–-\n")

    static func commandMatches(in transcript: String) -> [(Range<String.Index>, Command)] {
        let whole = NSRange(transcript.startIndex..., in: transcript)
        return commandPattern.matches(in: transcript, range: whole).compactMap { match in
            guard let range = Range(match.range, in: transcript) else { return nil }
            let before = transcript[..<range.lowerBound]
            let matched = transcript[range]
            let after = transcript[range.upperBound...]

            let precedingWord = before.split(whereSeparator: { !$0.isLetter && $0 != "'" }).last
                .map { $0.lowercased() }
            if let precedingWord, attachingWords.contains(precedingWord),
               !endsWithBoundary(before) {
                return nil
            }
            let pausedAfter = matched.last.map { isBoundary($0) } == true
            if !pausedAfter, after.first == "'" { return nil }  // "next item's"
            let followingWord = after.split(whereSeparator: { !$0.isLetter && $0 != "'" }).first
                .map { $0.lowercased() }
            if !pausedAfter, let followingWord, continuingWords.contains(followingWord),
               after.first?.isWhitespace == true {
                return nil
            }

            let command: Command
            if match.range(at: 1).location == NSNotFound {
                command = .sibling
            } else {
                let modifier = (transcript as NSString).substring(with: match.range(at: 1)).lowercased()
                command = modifier.hasPrefix("out") ? .outdent : .indent
            }
            return (range, command)
        }
    }

    private static func endsWithBoundary(_ text: Substring) -> Bool {
        guard let last = text.last(where: { !$0.isWhitespace }) else { return false }
        return isBoundary(last)
    }

    private static func isBoundary(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy(boundaryCharacters.contains)
    }

    // MARK: - Items

    private static func appendItem(_ raw: Substring, level: Int, to items: inout [Item]) {
        let text = tidy(raw)
        guard !text.isEmpty else { return }
        let ceiling = items.last.map { $0.level + 1 } ?? 0
        items.append(Item(level: min(level, ceiling), text: text))
    }

    /// Trims the pause punctuation a command leaves behind and capitalizes
    /// the first letter, as the recognizer would at a sentence start.
    static func tidy(_ raw: Substring) -> String {
        let pause: Set<Character> = [",", ";", ":", "—", "–", "-"]
        var text = Substring(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        while let first = text.first, pause.contains(first) || first.isWhitespace { text.removeFirst() }
        while let last = text.last, pause.contains(last) || last.isWhitespace { text.removeLast() }
        guard let first = text.first else { return "" }
        return first.uppercased() + text.dropFirst()
    }
}
