import Foundation

/// Spoken list commands in a dictated transcript.
///
/// "bullet" starts a top-level item, "sub bullet" one a level in and
/// "sub sub bullet" two in: absolute levels within the recording, so one
/// misheard command can't shift every item after it. "next item" starts a
/// sibling, "next item indented" one a level deeper and "next item out" one
/// a level shallower. The two kinds mix. A transcript without a command is
/// one paragraph; one that starts with "bullet" is a list even with a single
/// item.
///
/// The live recognizer seldom punctuates around a command spoken mid-flow
/// ("buy milk bullet call mom"), so no pause is needed. A command stays
/// text only when it reads as part of a sentence: after a word like "the"
/// or "a", or before one like "is", "on" or "points", with no pause between
/// ("the next item on my list", "he dodged a bullet", "bullet points").
/// Where the recognizer reports word timing, `punctuatingPauses` marks
/// real pauses around commands with commas, which then win over those
/// sentence rules.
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
        /// "bullet" (0), "sub bullet" (1), "sub sub bullet" (2).
        case level(Int)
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
            case .level(let absolute): pendingLevel = absolute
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
        guard hasCommands(transcript) else { return transcript }
        let items = split(transcript)
        return items.map { String(repeating: "    ", count: $0.level) + $0.text }
            .joined(separator: "\n")
    }

    /// Whether `transcript` holds at least one command, so it lands as list
    /// items rather than as a paragraph.
    public static func hasCommands(_ transcript: String) -> Bool {
        !commandMatches(in: transcript).isEmpty
    }

    /// The phrases to give a recognizer as hints, so it hears the commands
    /// as words rather than near misses.
    public static let spokenPhrases = [
        "bullet", "sub bullet", "sub sub bullet",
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
        pattern: #"\b(?:(next[\s,-]+item\b(?:[,.]?\s+(indented|indent(?:\s+it)?|in\s+dented|outdented|outdent|out(?!\s+of\b))(?![a-z]))?)|((?:sub[\s-]*){0,2})bullet\b)[.,;:!?…]*"#,
        options: [.caseInsensitive]
    )

    /// Words that make a command part of a sentence ("the next item").
    /// Words that also end an item ("call her", "do that") are left out.
    private static let attachingWords: Set<String> = [
        "the", "a", "an", "my", "your", "our", "their", "its", "each", "every",
    ]

    /// More words that make "bullet" a noun ("one bullet", "silver bullet").
    private static let bulletAttachingWords: Set<String> = [
        "one", "another", "this", "first", "last", "silver", "magic", "rubber", "stray",
    ]

    /// Words that continue a command as a noun phrase ("next item is").
    private static let continuingWords: Set<String> = [
        "is", "was", "are", "were", "will", "which", "would", "should", "could", "can", "must",
        "on", "of", "for", "that", "from", "here", "there", "please",
    ]

    /// More words that continue "bullet" ("bullet points", "bullet train").
    private static let bulletContinuingWords: Set<String> = [
        "point", "points", "train", "trains", "proof", "journal", "journals", "hole", "holes",
        "wound", "wounds", "list", "lists", "form", "style", "casing", "casings", "and",
    ]

    private static let boundaryCharacters = CharacterSet(charactersIn: ".,;:!?…—–-\n")

    /// `sentenceRules: false` finds every command phrase, even ones that
    /// read as part of a sentence.
    static func commandMatches(
        in transcript: String,
        sentenceRules: Bool = true
    ) -> [(Range<String.Index>, Command)] {
        let whole = NSRange(transcript.startIndex..., in: transcript)
        let ns = transcript as NSString
        return commandPattern.matches(in: transcript, range: whole).compactMap { match in
            guard let range = Range(match.range, in: transcript) else { return nil }
            let isBullet = match.range(at: 1).location == NSNotFound
            let before = transcript[..<range.lowerBound]
            let matched = transcript[range]
            let after = transcript[range.upperBound...]

            let precedingWord = before.split(whereSeparator: { !$0.isLetter && $0 != "'" }).last
                .map { $0.lowercased() }
            if sentenceRules, let precedingWord, !endsWithBoundary(before),
               attachingWords.contains(precedingWord)
                || (isBullet && bulletAttachingWords.contains(precedingWord)) {
                return nil
            }
            let pausedAfter = matched.last.map { isBoundary($0) } == true
            if sentenceRules, !pausedAfter, after.first == "'" { return nil }  // "next item's"
            let followingWord = after.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).first
                .map { $0.lowercased() }
            // "next item indented" is plainly a command, whatever follows.
            let hasModifier = !isBullet && match.range(at: 2).location != NSNotFound
            if sentenceRules, !pausedAfter, !hasModifier, let followingWord, after.first?.isWhitespace == true,
               continuingWords.contains(followingWord)
                || (isBullet && bulletContinuingWords.contains(followingWord)) {
                return nil
            }

            let command: Command
            if isBullet {
                let prefix = match.range(at: 3).location == NSNotFound ? "" : ns.substring(with: match.range(at: 3))
                command = .level(prefix.lowercased().components(separatedBy: "sub").count - 1)
            } else if match.range(at: 2).location == NSNotFound {
                command = .sibling
            } else {
                let modifier = ns.substring(with: match.range(at: 2)).lowercased()
                command = modifier.hasPrefix("out") ? .outdent : .indent
            }
            return (range, command)
        }
    }

    // MARK: - Pauses

    /// A word of a transcript with when it was spoken, in seconds, where
    /// the recognizer reported it.
    public struct TimedWord: Equatable, Sendable {
        public var text: String
        public var start: Double?
        public var end: Double?

        public init(text: String, start: Double?, end: Double?) {
            self.text = text
            self.start = start
            self.end = end
        }
    }

    /// The silence, in seconds, around a command that counts as a pause.
    public static let pauseThreshold = 0.3

    /// The words joined into a transcript, with a comma added wherever the
    /// speaker paused right before or after a command and the recognizer
    /// left no punctuation there. The comma tells `split` the phrase was
    /// said as a command, even where it reads like part of a sentence.
    public static func punctuatingPauses(_ words: [TimedWord], threshold: Double = pauseThreshold) -> String {
        let text = words.map(\.text).joined()
        // Character offsets where each word starts and ends in `text`.
        var bounds: [(start: Int, end: Int)] = []
        var offset = 0
        for word in words {
            bounds.append((offset, offset + word.text.count))
            offset += word.text.count
        }
        func gap(before index: Int) -> Double? {
            guard index > 0, index < words.count,
                  let end = words[index - 1].end, let start = words[index].start else { return nil }
            return start - end
        }
        func wordIndex(atOffset target: Int, starting: Bool) -> Int? {
            bounds.firstIndex { starting ? $0.start <= target && target < $0.end : $0.start < target && target <= $0.end }
        }

        var insertions: [Int] = []  // character offsets to put a comma at
        let characters = Array(text)
        for (range, _) in commandMatches(in: text, sentenceRules: false) {
            let lower = text.distance(from: text.startIndex, to: range.lowerBound)
            let matchedEnd = text.distance(from: text.startIndex, to: range.upperBound)
            var upper = matchedEnd
            while upper > lower, isBoundary(characters[upper - 1]) { upper -= 1 }
            // Before: only where no punctuation already ends the last word.
            if let first = wordIndex(atOffset: lower, starting: true),
               let gap = gap(before: first), gap >= threshold {
                let end = trimmedEnd(of: bounds[first - 1], in: characters)
                if end > 0, !isBoundary(characters[end - 1]) { insertions.append(end) }
            }
            // After: only where the phrase didn't already end in punctuation.
            if upper == matchedEnd,
               let last = wordIndex(atOffset: upper, starting: false),
               let gap = gap(before: last + 1), gap >= threshold {
                insertions.append(trimmedEnd(of: bounds[last], in: characters))
            }
        }
        var result = characters
        for offset in Set(insertions).sorted(by: >) { result.insert(",", at: offset) }
        return String(result)
    }

    /// The offset just past a word's last non-space character.
    private static func trimmedEnd(of bound: (start: Int, end: Int), in characters: [Character]) -> Int {
        var end = bound.end
        while end > bound.start, characters[end - 1].isWhitespace { end -= 1 }
        return end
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
