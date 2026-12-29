import Foundation

/// Text whose exact katakana reading is known from the keys.
struct TypedText: Sendable {
    var range: NSRange
    var reading: String
}

/// Replacements in text for which no candidates are open.
struct Correction: Sendable {
    struct Change: Equatable, Sendable {
        /// Where the replacement is in the corrected text.
        var location: Int
        let pair: Refusals.Pair
    }

    private(set) var text: String
    private(set) var changes = [Change]()
    /// What was looked at, at its places in the corrected text.
    private(set) var ranges = [NSRange]()
    private(set) var typed = [TypedText]()

    var summary: String { changes.map { "\($0.pair.word) → \($0.pair.replacement)" }.joined(separator: "、") }

    enum Level: Sendable {
        /// The user chooses with Tab.
        case suggested
        /// Also shown while the sentence may still go on.
        case certain
        /// Nobody looks at these first.
        case automatic

        fileprivate func accepts(_ proposal: ZenzRanker.Proposal) -> Bool {
            if self == .suggested { return true }
            if proposal.word.unicodeScalars.contains(where: Correction.isRare) { return false }
            // None of the 5400 correct sentences was made wrong by such a change.
            if proposal.isLeftInKana, proposal.margin >= 5 { return true }
            if proposal.isFromReading, self == .automatic { return false }
            // Of 4800 correct sentences these change 3.
            return proposal.margin >= (proposal.isName ? 5 : 8)
        }
    }

    /// The IME does not pick such kanji by mistake; they are in names like 綺世, which the model does not know.
    private static func isRare(_ scalar: Unicode.Scalar) -> Bool {
        guard (0x4E00...0x9FFF).contains(scalar.value) else { return false }
        // The second level of JIS X 0208 starts at 989F.
        guard let code = String(scalar).data(using: .shiftJIS), code.count == 2 else { return true }
        return Int(code[0]) << 8 | Int(code[1]) >= 0x989F
    }

    /// Nil if `word` is not at `location`.
    init?(of text: String, at location: Int, pair: Refusals.Pair) {
        let word = NSRange(location: location, length: pair.word.utf16.count)
        guard location >= 0, NSMaxRange(word) <= text.utf16.count, (text as NSString).substring(with: word) == pair.word else { return nil }
        self.text = (text as NSString).replacingCharacters(in: word, with: pair.replacement)
        changes = [Change(location: location, pair: pair)]
    }

    /// `ranges` are in ascending order and do not overlap.
    init(of text: String, in ranges: [NSRange], typed: [TypedText], accepting level: Level, engine: Engine) throws {
        self.text = text
        self.ranges = ranges
        self.typed = typed
        // From the start, because the model takes the words before for correct.
        for index in ranges.indices {
            var done = 0
            for sentence in Self.sentences(of: self.text as NSString, in: self.ranges[index]) {
                var range = NSRange(location: sentence.location + done, length: sentence.length)
                // Each answer names only the best replacement, and the next may depend on it.
                for _ in 0..<4 {
                    let typed = self.typed.first { NSUnionRange($0.range, range) == $0.range }
                    guard let proposal = try engine.proposal(for: self.text, range: range, clause: nil, typed: typed), level.accepts(proposal) else { break }
                    let difference = apply(proposal)
                    range.length += difference
                    done += difference
                }
            }
        }
        for part in typed.indices {
            for index in ranges.indices {
                for _ in 0..<4 {
                    let within = NSIntersectionRange(self.ranges[index], self.typed[part].range)
                    guard within.length > 0, let proposal = try engine.proposal(for: self.text, range: within, typed: self.typed[part]), level.accepts(proposal),
                          // What was changed above must not change again.
                          !changes.contains(where: { NSIntersectionRange(NSRange(location: $0.location, length: $0.pair.replacement.utf16.count),
                                                                         NSRange(location: proposal.location, length: proposal.word.utf16.count)).length > 0 })
                    else { break }
                    _ = apply(proposal)
                }
            }
        }
        changes.sort { $0.location < $1.location }
    }

    /// Returns by how much the text has grown.
    private mutating func apply(_ proposal: ZenzRanker.Proposal) -> Int {
        let word = NSRange(location: proposal.location, length: proposal.word.utf16.count)
        let difference = proposal.replacement.utf16.count - word.length
        func moved(_ range: NSRange) -> NSRange {
            if range.location > word.location { return NSRange(location: range.location + difference, length: range.length) }
            return NSMaxRange(range) > word.location ? NSRange(location: range.location, length: range.length + difference) : range
        }
        text = (text as NSString).replacingCharacters(in: word, with: proposal.replacement)
        ranges = ranges.map(moved)
        for index in typed.indices { typed[index].range = moved(typed[index].range) }
        for index in changes.indices where changes[index].location > word.location { changes[index].location += difference }
        changes.append(Change(location: word.location, pair: .init(word: proposal.word, replacement: proposal.replacement)))
        return difference
    }

    /// The model looks at only so much at a time.
    private static func sentences(of text: NSString, in range: NSRange) -> [NSRange] {
        var result = [NSRange](), start = range.location
        while start < NSMaxRange(range) {
            let rest = NSRange(location: start, length: min(80, NSMaxRange(range) - start))
            let stop = text.rangeOfCharacter(from: CharacterSet(charactersIn: "。！？!?").union(.newlines), range: rest)
            let end = stop.location == NSNotFound ? NSMaxRange(rest) : NSMaxRange(stop)
            result.append(NSRange(location: start, length: end - start))
            start = end
        }
        return result
    }
}
