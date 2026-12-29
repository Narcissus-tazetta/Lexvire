import Accelerate
import Foundation

/// Proposes another spelling with the same reading for a word in the composition.
/// llama.cpp contexts are not thread-safe, so calls must not overlap; `lock` enforces that.
final class ZenzRanker: @unchecked Sendable {
    struct Proposal: Codable, Equatable, Sendable {
        let word: String
        /// Where the word starts in the given text.
        let location: Int
        let replacement: String
        let margin: Float
        /// The text after replacement, used to look the clause up in the candidate list.
        let replacedText: String
        /// From the list of names. Apple's candidates often do not contain these.
        var isName = false
        /// From converting the whole sentence again. May span clauses, which Apple's candidates cannot change together.
        var isFromReading = false
        /// The IME left the word in hiragana, and the replacement writes it in kanji.
        var isLeftInKana: Bool { ZenzRanker.isLeftInKana(word, replacement) }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// Smaller margins change more sentences that were already correct: of 2400, 4 changed five more than 5 did.
    static let requiredMargin: Float = 5
    /// Writing in kanji what the IME left in hiragana is at worst a matter of taste in nearly all cases,
    /// so it needs less: of 4800 correct sentences this changes 25 more.
    private static func requiredMargin(from word: String, to replacement: String) -> Float {
        isLeftInKana(word, replacement) ? 2 : requiredMargin
    }

    private static func isLeftInKana(_ word: String, _ replacement: String) -> Bool {
        word.unicodeScalars.allSatisfy { (0x3041...0x3096).contains($0.value) } && replacement.unicodeScalars.contains(where: isKanji)
    }

    private static let branches = 6
    private static let maxWordTokens = 8
    private static let batchTokens = 512

    private struct Word {
        let range: NSRange
        let surface: String
        let reading: String
    }

    /// Text that is spelled differently from the listed names with the same reading.
    private struct Suspect {
        let span: Word
        let names: [String]
        let left, right, reading: String
    }

    private struct Key: Hashable {
        let left, surface, reading, right, rightReading: String
    }

    private let lock = NSLock()
    private var nameList: NameList?
    private var isBlocked: @Sendable (_ word: String, _ replacement: String) -> Bool = { _, _ in false }
    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocabulary: OpaquePointer
    private let memory: llama_memory_t
    private let batch: OpaquePointer
    private let vocabularySize: Int
    private let end: llama_token
    /// Tokens that can be part of a word written only in kanji.
    private let isUsable: [Bool]
    private var cache = [Key: (replacement: String, margin: Float)?]()

    init(modelPath: String) throws {
        llama_log_set({ level, text, _ in
            if level == GGML_LOG_LEVEL_ERROR, let text { fputs(String(cString: text), stderr) }
        }, nil)
        llama_backend_init()
        // Upstream llama.cpp does not know the model's pre-tokenizer name; azooKey's fork handles it exactly like GPT-2.
        var overrides = [llama_model_kv_override(), llama_model_kv_override()]
        overrides[0].tag = LLAMA_KV_OVERRIDE_TYPE_STR
        withUnsafeMutableBytes(of: &overrides[0].key) { $0.copyBytes(from: "tokenizer.ggml.pre".utf8) }
        withUnsafeMutableBytes(of: &overrides[0].val_str) { $0.copyBytes(from: "gpt-2".utf8) }
        let loaded = overrides.withUnsafeBufferPointer { overrides in
            var parameters = llama_model_default_params()
            parameters.n_gpu_layers = -1
            parameters.kv_overrides = overrides.baseAddress
            return llama_model_load_from_file(modelPath, parameters)
        }
        guard let loaded else { throw Failure("zenz model could not be loaded: \(modelPath)") }
        var parameters = llama_context_default_params()
        parameters.n_ctx = UInt32(Self.batchTokens)
        parameters.n_batch = UInt32(Self.batchTokens)
        parameters.n_ubatch = UInt32(Self.batchTokens)
        parameters.n_seq_max = UInt32(Self.branches + 2)
        parameters.kv_unified = true
        parameters.n_threads = 1
        parameters.n_threads_batch = 1
        guard let context = llama_init_from_model(loaded, parameters) else { throw Failure("zenz context could not be created") }
        guard let batch = llama_batch_ext_init(context) else { throw Failure("zenz batch could not be created") }
        model = loaded
        self.context = context
        self.batch = batch
        memory = llama_get_memory(context)
        vocabulary = llama_model_get_vocab(loaded)
        vocabularySize = Int(llama_vocab_n_tokens(vocabulary))
        // The file declares <s> as the end token, but the model ends its output with </s>.
        let vocabulary = vocabulary
        guard let end = (0..<llama_token(vocabularySize)).first(where: { String(cString: llama_vocab_get_text(vocabulary, $0)) == "</s>" })
        else { throw Failure("zenz end token missing") }
        self.end = end
        isUsable = (0..<llama_token(vocabularySize)).map { token in
            var buffer = [CChar](repeating: 0, count: 64)
            let count = Int(llama_token_to_piece(vocabulary, token, &buffer, Int32(buffer.count), 0, false))
            guard count > 0 else { return false }
            // Rare characters are made of several tokens that mean nothing alone.
            guard let text = String(bytes: buffer.prefix(count).map(UInt8.init(bitPattern:)), encoding: .utf8) else { return true }
            return text.unicodeScalars.allSatisfy(Self.isKanji)
        }
    }

    deinit {
        llama_batch_ext_free(batch)
        llama_free(context)
        llama_model_free(model)
    }

    var names: NameList? {
        get { lock.withLock { nameList } }
        set { lock.withLock { nameList = newValue } }
    }

    /// Decides which proposals are never made.
    func block(_ isBlocked: @escaping @Sendable (_ word: String, _ replacement: String) -> Bool) { lock.withLock { self.isBlocked = isBlocked } }

    /// `snapshot` is the text followed by the marked range as "location:length".
    /// `clause` is a part of it whose exact katakana reading is known; other readings are guessed from the spelling.
    /// `typed` is the reading of a longer part. A guess that does not occur in it is wrong, as is any proposal made from it.
    func proposal(for snapshot: [String], clause: (range: NSRange, reading: String)? = nil, typed: (range: NSRange, reading: String)? = nil) throws -> Proposal? {
        lock.lock()
        defer { lock.unlock() }
        let bounds = snapshot[1].split(separator: ":").compactMap { Int($0) }
        let text = snapshot[0] as NSString
        guard bounds.count == 2, bounds[1] > 0, bounds[0] + bounds[1] <= text.length else { return nil }
        let start = text.rangeOfComposedCharacterSequence(at: max(0, bounds[0] - 40)).location
        let known = typed.flatMap { NSMaxRange($0.range) <= text.length && Self.isReading($0.reading, of: text.substring(with: $0.range)) ? $0 : nil }
        func isPossible(_ word: Word) -> Bool {
            guard let known, NSUnionRange(known.range, NSRange(location: start + word.range.location, length: word.range.length)) == known.range else { return true }
            return known.reading.contains(word.reading)
        }
        let markedEnd = bounds[0] + bounds[1]
        let limit = min(text.length, markedEnd + 8)
        let window = text.substring(with: NSRange(location: start, length: limit - start)) as NSString
        let tokens: [Word]
        if let clause, clause.range.location >= start {
            let range = NSRange(location: clause.range.location - start, length: clause.range.length)
            // The clause ends where the IME says, even where the tokenizer would see a word across the boundary.
            tokens = Self.tokenize(window.substring(to: range.location))
                + Self.align(Self.tokenize(window.substring(with: range), at: range.location), reading: clause.reading)
                + Self.tokenize(window.substring(from: NSMaxRange(range)), at: NSMaxRange(range))
        } else {
            tokens = Self.tokenize(window as String)
        }
        var best: Proposal?
        if cache.count > 512 { cache.removeAll(keepingCapacity: true) }
        let words = Self.words(tokens).filter {
            start + $0.word.range.location >= bounds[0] && start + NSMaxRange($0.word.range) <= markedEnd && isPossible($0.word)
        }.suffix(12)
        let keys = words.map { item in
            let (right, rightReading) = Self.following(NSMaxRange(item.word.range), in: tokens[item.next...])
            return Key(left: window.substring(to: item.word.range.location), surface: item.word.surface, reading: item.word.reading,
                       right: right, rightReading: rightReading)
        }
        let new = keys.filter { cache[$0] == nil }
        for (key, current) in zip(new, try score(new.map { ($0.left, $0.reading + $0.rightReading, $0.surface + $0.right) })) {
            // A log probability never exceeds zero, so nothing can beat a word this likely by the required margin.
            // Most words end here, after a single pass through the model for all of them.
            cache[key] = .some(current <= -Self.requiredMargin ? try alternative(to: key, current: current) : nil)
        }
        for (key, item) in zip(keys, words) {
            if let answer = cache[key]!, answer.margin >= Self.requiredMargin, answer.margin > best?.margin ?? -.infinity,
               !isBlocked(item.word.surface, answer.replacement), !isPartOfName(item.word, tokens: tokens) {
                let replaced = window.replacingCharacters(in: item.word.range, with: answer.replacement)
                best = Proposal(word: item.word.surface, location: start + item.word.range.location, replacement: answer.replacement, margin: answer.margin, replacedText: replaced)
            }
        }
        guard let nameList else { return best }
        var spans = [Word]()
        if let clause, clause.range.location >= start {
            let range = NSRange(location: clause.range.location - start, length: clause.range.length)
            spans.append(Word(range: range, surface: window.substring(with: range), reading: clause.reading))
        }
        let within = NSRange(location: bounds[0] - start, length: bounds[1]), clauseRange = spans.first?.range
        let pieces = Self.pieces(of: tokens)
        spans += Self.spans(pieces, within: within, startingAt: Set(tokens.map(\.range.location))).filter { $0.range != clauseRange }
        // The tokenizer reads 佐々木ろうき as 佐々・木ろう・き. Where it cuts through a kanji word like that, kanji and kana are read apart.
        let separated = Self.tokenizeByScript(window as String)
        let cuts = separated.map(\.range).filter { word in
            Self.isKanji(window.substring(with: word).unicodeScalars.first!) && tokens.contains { NSLocationInRange($0.range.location, word) && $0.range.location > word.location }
        }
        if !cuts.isEmpty {
            let ends = Set(pieces.map { NSMaxRange($0.range) })
            spans += Self.spans(Self.pieces(of: separated), within: within, startingAt: Set(tokens.map(\.range.location))).filter { span in
                span.range != clauseRange && ends.contains(NSMaxRange(span.range)) && cuts.contains { NSUnionRange($0, span.range) == span.range }
            }
        }
        let suspects = spans.compactMap { span -> Suspect? in
            // The list has no shorter readings.
            guard span.reading.count >= 4, isPossible(span) else { return nil }
            let listed = nameList.words(for: Self.hiragana(span.reading))
            // A current spelling that is in the list itself is left alone. That condition carries most of the evidence,
            // so a smaller margin than for ordinary words is enough.
            let names = listed.filter(\.isSuggested).map(\.word)
            guard !names.isEmpty, !listed.contains(where: { $0.word == span.surface }) else { return nil }
            let (right, rightReading) = Self.following(NSMaxRange(span.range), in: pieces[...])
            // The model repeats what it has seen, so the same misspelling earlier on would make this one look right.
            let before = window.range(of: span.surface, options: .backwards, range: NSRange(location: 0, length: span.range.location))
            let from = before.location == NSNotFound ? 0 : NSMaxRange(before)
            let left = window.substring(with: NSRange(location: from, length: span.range.location - from))
            return Suspect(span: span, names: names, left: left, right: right, reading: span.reading + rightReading)
        }
        for (suspect, current) in zip(suspects, try score(suspects.map { ($0.left, $0.reading, $0.span.surface + $0.right) })) {
            let span = suspect.span
            guard let answer = try name(for: suspect, current: current), answer.margin > best?.margin ?? 0 else { continue }
            let replaced = window.replacingCharacters(in: span.range, with: answer.replacement)
            // The same correction as an ordinary word can be chosen from Apple's candidates.
            if replaced == best?.replacedText { continue }
            best = Proposal(word: span.surface, location: start + span.range.location, replacement: answer.replacement, margin: answer.margin, replacedText: replaced, isName: true)
        }
        return best
    }

    /// Up to five characters after `position`, which tell the model how the sentence goes on.
    private static func following(_ position: Int, in tokens: ArraySlice<Word>) -> (text: String, reading: String) {
        var text = "", reading = "", position = position
        for token in tokens where token.range.location >= position {
            // An unfinished romaji key such as "k" is not part of the sentence yet.
            guard token.range.location == position, !token.surface.unicodeScalars.contains(where: \.isASCII),
                  text.count + token.surface.count <= 5 else { break }
            text += token.surface
            reading += token.reading
            position = NSMaxRange(token.range)
        }
        return (text, reading)
    }

    /// The tokenizer joins the end of a misconverted name with the particle after it, as in 記憶・し・あの, so hiragana is taken letter by letter.
    private static func pieces(of tokens: [Word]) -> [Word] {
        tokens.flatMap { token -> [Word] in
            guard token.surface.utf16.count > 1, token.reading.utf16.count == token.surface.utf16.count,
                  token.surface.unicodeScalars.allSatisfy({ (0x3041...0x3096).contains($0.value) }) else { return [token] }
            return (0..<token.range.length).map { index in
                let place = NSRange(location: index, length: 1)
                return Word(range: NSRange(location: token.range.location + index, length: 1), surface: (token.surface as NSString).substring(with: place),
                            reading: (token.reading as NSString).substring(with: place))
            }
        }
    }

    /// Runs of adjacent tokens that could together be one misconverted name.
    private static func spans(_ tokens: [Word], within bounds: NSRange, startingAt starts: Set<Int>? = nil) -> [Word] {
        var result = [Word]()
        for first in tokens.indices where tokens[first].range.location >= bounds.location && starts?.contains(tokens[first].range.location) ?? true {
            var span = tokens[first]
            for next in first..<min(tokens.count, first + 16) {
                if next > first {
                    guard tokens[next].range.location == NSMaxRange(span.range) else { break }
                    span = Word(range: NSUnionRange(span.range, tokens[next].range), surface: span.surface + tokens[next].surface,
                                reading: span.reading + tokens[next].reading)
                }
                guard NSMaxRange(span.range) <= NSMaxRange(bounds), span.reading.count <= 32 else { break }
                result.append(span)
            }
        }
        return result
    }

    /// Whether the word is inside a longer listed name, such as 匝瑳 in 匝瑳市. The model does not know rare names and would break them.
    private func isPartOfName(_ word: Word, tokens: [Word]) -> Bool {
        guard let nameList else { return false }
        let near = NSRange(location: max(0, word.range.location - 8), length: min(8, word.range.location) + word.range.length + 8)
        return Self.spans(tokens, within: near).contains { span in
            span.range.length > word.range.length && NSUnionRange(span.range, word.range) == span.range
                && nameList.words(for: Self.hiragana(span.reading)).contains { $0.word == span.surface }
        }
    }

    /// ICU's transform turns ー into a vowel.
    private static func hiragana(_ katakana: String) -> String {
        String(String.UnicodeScalarView(katakana.unicodeScalars.map { (0x30A1...0x30F6).contains($0.value) ? Unicode.Scalar($0.value - 0x60)! : $0 }))
    }

    private func name(for suspect: Suspect, current: Float) throws -> (replacement: String, margin: Float)? {
        let required: Float = suspect.span.reading.count >= 6 ? 1 : 4
        guard current <= -required else { return nil }
        let names = suspect.names.filter { !isBlocked(suspect.span.surface, $0) }.prefix(24)
        var best: (replacement: String, margin: Float)?
        for start in stride(from: 0, to: names.count, by: Self.branches) {
            let group = Array(names[start..<min(names.count, start + Self.branches)])
            for (name, score) in zip(group, try score(left: suspect.left, reading: suspect.reading, outputs: group.map { $0 + suspect.right }))
            where score - current >= max(required, best?.margin ?? 0) { best = (name, score - current) }
        }
        return best
    }

    private func alternative(to word: Key, current: Float) throws -> (replacement: String, margin: Float)? {
        let candidates = try generate(left: word.left, reading: word.reading).filter { candidate in
            guard candidate != word.surface else { return false }
            let tokens = Self.tokenize(candidate)
            return tokens.count == 1 && tokens[0].reading == word.reading
        }
        guard !candidates.isEmpty else { return nil }
        let scores = try score(left: word.left, reading: word.reading + word.rightReading, outputs: candidates.map { $0 + word.right })
        let winner = candidates.indices.max { scores[$0] < scores[$1] }!
        return (candidates[winner], scores[winner] - current)
    }

    // MARK: - Whole sentences

    /// Converts the text in `whole` again from its exact katakana reading and returns the difference that improves it most.
    /// Unlike `proposal`, this also sees words with kana in them. Only changes inside `bounds` count.
    func proposal(for text: String, whole: NSRange, reading: String, within bounds: NSRange) throws -> Proposal? {
        lock.lock()
        defer { lock.unlock() }
        let all = text as NSString
        guard whole.length > 0, NSMaxRange(whole) <= all.length else { return nil }
        let current = all.substring(with: whole)
        guard Self.isReading(reading, of: current) else { return nil }
        let line = all.lineRange(for: NSRange(location: whole.location, length: 0)).location
        let left = all.substring(with: NSRange(location: line, length: whole.location - line))
        let tokens = Self.tokenize(current)
        var changes = [(range: NSRange, replacement: String)]()
        for candidate in try rewrites(of: current, left: left, reading: reading) {
            for change in Self.differences(from: current, to: candidate) {
                // Whole words, so that the user sees 勝って → 買って and a refusal does not cover every 勝.
                let touched = tokens.filter { $0.range.location < max(NSMaxRange(change.range), change.range.location + 1) && NSMaxRange($0.range) > change.range.location }
                let range = touched.reduce(change.range) { NSUnionRange($0, $1.range) }
                let word = (current as NSString).substring(with: range)
                let start = change.range.location - range.location
                let replacement = (word as NSString).replacingCharacters(in: NSRange(location: start, length: change.range.length), with: change.replacement)
                guard whole.location + range.location >= bounds.location, whole.location + NSMaxRange(range) <= NSMaxRange(bounds),
                      !word.isEmpty, !replacement.isEmpty, (word + replacement).unicodeScalars.allSatisfy(Self.isJapanese),
                      !changes.contains(where: { $0.range == range && $0.replacement == replacement }), !isBlocked(word, replacement),
                      !isPartOfName(Word(range: range, surface: word, reading: ""), tokens: tokens) else { continue }
                changes.append((range, replacement))
            }
        }
        guard !changes.isEmpty else { return nil }
        let texts = changes.map { (current as NSString).replacingCharacters(in: $0.range, with: $0.replacement) }
        let scores = try scoreAll(left: left, reading: reading, outputs: [current] + texts)
        let useful = changes.indices.filter { index in
            let word = (current as NSString).substring(with: changes[index].range)
            return scores[index + 1] - scores[0] >= Self.requiredMargin(from: word, to: changes[index].replacement)
                && Self.keepsReading(reading, from: current, to: texts[index])
        }
        guard let best = useful.max(by: { scores[$0 + 1] < scores[$1 + 1] }) else { return nil }
        let margin = scores[best + 1] - scores[0]
        return Proposal(word: (current as NSString).substring(with: changes[best].range), location: whole.location + changes[best].range.location,
                        replacement: changes[best].replacement, margin: margin,
                        replacedText: all.replacingCharacters(in: whole, with: texts[best]), isFromReading: true)
    }

    /// Continues the text differently wherever the model would have preferred another token.
    private func rewrites(of text: String, left: String, reading: String) throws -> [String] {
        let prompt = try prompt(left: left, reading: reading), tokens = try encode(text) + [end]
        // Every branch may become a little longer than the text.
        guard prompt.count + tokens.count * 2 < Self.batchTokens else { return [] }
        llama_memory_clear(memory, false)
        let indices = try run((prompt + tokens.dropLast()).enumerated().map { ($1, $0, 0, $0 >= prompt.count - 1) }).suffix(tokens.count)
        var points = [(place: Int, token: llama_token, gap: Float)]()
        for (place, index) in indices.enumerated() {
            let values = try logits(index), current = values[Int(tokens[place])]
            let top = llama_token(values.indices.max { values[$0] < values[$1] }!)
            if top != tokens[place], values[Int(top)] - current > 0.5 { points.append((place, top, values[Int(top)] - current)) }
        }
        points = Array(points.sorted { $0.gap > $1.gap }.prefix(Self.branches))
        var outputs = points.map { Array(tokens[..<$0.place]) + [$0.token] }
        var active = outputs.indices.filter { outputs[$0].last != end }
        var used = prompt.count + tokens.count
        for branch in active { llama_memory_seq_cp(memory, 0, llama_seq_id(branch + 1), 0, llama_pos(prompt.count + points[branch].place)) }
        while !active.isEmpty, used + active.count <= Self.batchTokens {
            used += active.count
            let results = try run(active.map { (outputs[$0].last!, prompt.count + outputs[$0].count - 1, $0 + 1, true) })
            for (branch, index) in zip(active, results) {
                let values = try logits(index)
                outputs[branch].append(llama_token(values.indices.max { values[$0] < values[$1] }!))
            }
            active = active.filter { outputs[$0].last != end && outputs[$0].count < tokens.count + 8 }
        }
        return outputs.filter { $0.last == end }.compactMap { decode($0.dropLast()) }
    }

    /// Each separate difference, and all of them as one for spellings that only make sense together.
    private static func differences(from text: String, to other: String) -> [(range: NSRange, replacement: String)] {
        let old = Array(text), new = Array(other)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in new.difference(from: old) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var ranges = [(old: Range<Int>, new: Range<Int>)](), i = 0, j = 0
        while i < old.count || j < new.count {
            let start = (i, j)
            while removed.contains(i) || inserted.contains(j) { if removed.contains(i) { i += 1 } else { j += 1 } }
            if start != (i, j) { ranges.append((start.0..<i, start.1..<j)) } else { i += 1; j += 1 }
        }
        if ranges.count > 1 { ranges.append((ranges[0].old.lowerBound..<ranges.last!.old.upperBound, ranges[0].new.lowerBound..<ranges.last!.new.upperBound)) }
        return ranges.map { range in
            (NSRange(location: String(old[..<range.old.lowerBound]).utf16.count, length: String(old[range.old]).utf16.count), String(new[range.new]))
        }
    }

    /// Whether `new` can still be read as what was typed. The model sometimes prefers a word that only sounds similar, such as 亭主 for 店主.
    /// Only the tokenizer knows readings, so where it already misreads `old` it is not asked.
    private static func keepsReading(_ reading: String, from old: String, to new: String) -> Bool {
        func read(_ text: String) -> String { tokenize(text).map(\.reading).joined() }
        let typed = String(String.UnicodeScalarView(reading.unicodeScalars.filter { isJapanese($0) }))
        return read(old) != typed || read(new) == typed
    }

    /// Whether the kana in `text` appear in `reading` in the same order, with something left for everything between them.
    /// Otherwise the keys that were seen are not what became this text.
    static func isReading(_ reading: String, of text: String) -> Bool {
        let kana = Array(reading.unicodeScalars)
        var ends: Set<Int> = [0], wasOther = false
        for scalar in text.unicodeScalars {
            let isHiragana = (0x3041...0x3094).contains(scalar.value)
            if isHiragana || (0x30A1...0x30F4).contains(scalar.value) || scalar == "ー" {
                let expected = isHiragana ? Unicode.Scalar(scalar.value + 0x60)! : scalar
                ends = Set(ends.lazy.filter { $0 < kana.count && kana[$0] == expected }.map { $0 + 1 })
                wasOther = false
            } else if !wasOther {
                guard let first = ends.min(), first < kana.count else { return false }
                ends = Set(first + 1...kana.count)
                wasOther = true
            }
            if ends.isEmpty { return false }
        }
        return ends.contains(kana.count)
    }

    // MARK: - Text

    private static func isJapanese(_ scalar: Unicode.Scalar) -> Bool {
        isKanji(scalar) || (0x3041...0x3096).contains(scalar.value) || (0x30A1...0x30F6).contains(scalar.value) || scalar == "ー"
    }

    private static func isKanji(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00...0x9FFF).contains(scalar.value) || scalar == "々"
    }

    private static func tokenize(_ text: String, at offset: Int = 0) -> [Word] {
        let string = text as CFString
        let tokenizer = CFStringTokenizerCreate(nil, string, CFRange(location: 0, length: CFStringGetLength(string)),
                                                kCFStringTokenizerUnitWord, Locale(identifier: "ja") as CFLocale)
        var words = [Word]()
        while !CFStringTokenizerAdvanceToNextToken(tokenizer).isEmpty {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let bounds = NSRange(location: range.location, length: range.length)
            let surface = (text as NSString).substring(with: bounds)
            let isKana = surface.unicodeScalars.allSatisfy { (0x3040...0x30FF).contains($0.value) }
            let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String
            let reading = isKana ? surface.applyingTransform(.hiraganaToKatakana, reverse: false)
                : latin?.applyingTransform(.latinToHiragana, reverse: false)?.applyingTransform(.hiraganaToKatakana, reverse: false)
            words.append(Word(range: NSRange(location: offset + bounds.location, length: bounds.length), surface: surface, reading: reading ?? surface))
        }
        return words
    }

    private static func tokenizeByScript(_ text: String) -> [Word] {
        var result = [Word](), run = "", start = 0
        for character in text {
            if let last = run.last, isKanji(last.unicodeScalars.first!) != isKanji(character.unicodeScalars.first!) {
                result += tokenize(run, at: start)
                start += run.utf16.count
                run = ""
            }
            run.append(character)
        }
        return result + tokenize(run, at: start)
    }

    /// Corrects the guessed readings of a clause whose whole reading is known, such as 大谷 read as オオヤ instead of オオタニ.
    private static func align(_ tokens: [Word], reading: String) -> [Word] {
        guard !tokens.isEmpty else { return tokens }
        var first = 0, last = tokens.count - 1
        var rest = Substring(reading)
        while first < last, rest.hasPrefix(tokens[first].reading) {
            rest = rest.dropFirst(tokens[first].reading.count)
            first += 1
        }
        while first < last, rest.hasSuffix(tokens[last].reading) {
            rest = rest.dropLast(tokens[last].reading.count)
            last -= 1
        }
        guard !rest.isEmpty, first < last || rest != tokens[first].reading else { return tokens }
        // Which part of the reading belongs to which of several misread tokens is unknown, so they become one.
        let merged = tokens[first...last].dropFirst().reduce(tokens[first]) {
            Word(range: NSUnionRange($0.range, $1.range), surface: $0.surface + $1.surface, reading: "")
        }
        return tokens[..<first] + [Word(range: merged.range, surface: merged.surface, reading: String(rest))] + tokens[(last + 1)...]
    }

    /// Kanji words of two or more characters, each with the index of the token after it.
    private static func words(_ tokens: [Word]) -> [(word: Word, next: Int)] {
        var result = [(word: Word, next: Int)]()
        var index = 0
        while index < tokens.count {
            var word = tokens[index]
            index += 1
            guard word.surface.unicodeScalars.allSatisfy(isKanji) else { continue }
            // A wrong conversion such as 高生 is not a word, so the tokenizer splits it into single characters.
            while word.surface.count < 2 || tokens[index - 1].surface.count == 1, index < tokens.count,
                  tokens[index].range.location == NSMaxRange(word.range), tokens[index].surface.count == 1,
                  tokens[index].surface.unicodeScalars.allSatisfy(isKanji) {
                let next = tokens[index]
                word = Word(range: NSUnionRange(word.range, next.range), surface: word.surface + next.surface, reading: word.reading + next.reading)
                index += 1
            }
            if word.surface.count >= 2 { result.append((word, index)) }
        }
        return result
    }

    // MARK: - Model

    private func encode(_ text: String, addingStart: Bool = false) throws -> [llama_token] {
        let normalized = text.replacingOccurrences(of: " ", with: "\u{3000}").replacingOccurrences(of: "\n", with: "")
        var tokens = [llama_token](repeating: 0, count: normalized.utf8.count + 2)
        let count = llama_tokenize(vocabulary, normalized, Int32(normalized.utf8.count), &tokens, Int32(tokens.count), addingStart, false)
        guard count >= 0 else { throw Failure("zenz tokenization failed") }
        return Array(tokens.prefix(Int(count)))
    }

    private func decode(_ tokens: [llama_token]) -> String? {
        var bytes = [UInt8]()
        for token in tokens {
            var buffer = [CChar](repeating: 0, count: 64)
            let count = llama_token_to_piece(vocabulary, token, &buffer, Int32(buffer.count), 0, false)
            guard count > 0 else { return nil }
            bytes += buffer.prefix(Int(count)).map(UInt8.init(bitPattern:))
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    /// Runs the entries and returns the batch index of each.
    private func run(_ entries: [(token: llama_token, position: Int, sequence: Int, output: Bool)]) throws -> [Int32] {
        llama_batch_ext_clear(batch)
        let indices = try entries.map { entry in
            let index = llama_batch_ext_add_token(batch, llama_seq_id(entry.sequence), entry.token)
            guard index >= 0 else { throw Failure("zenz batch error \(index)") }
            var position = llama_pos(entry.position)
            guard llama_batch_ext_set_pos(batch, index, &position), llama_batch_ext_set_output_logits(batch, index, entry.output)
            else { throw Failure("zenz batch entry rejected") }
            return index
        }
        let status = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
        guard status == 0 else { throw Failure("zenz inference failed \(status)") }
        return indices
    }

    private func logits(_ index: Int32) throws -> UnsafeBufferPointer<Float> {
        guard let values = llama_get_logits_ith(context, index) else { throw Failure("zenz logits missing") }
        return UnsafeBufferPointer(start: values, count: vocabularySize)
    }

    private static func logProbability(_ token: llama_token, in logits: UnsafeBufferPointer<Float>) -> Float {
        let peak = vDSP.maximum(logits)
        return logits[Int(token)] - peak - log(vDSP.sum(vForce.exp(vDSP.add(-peak, logits))))
    }

    private func prompt(left: String, reading: String) throws -> [llama_token] {
        let context = left.suffix(40)
        return try encode((context.isEmpty ? "" : "\u{EE02}" + context) + "\u{EE00}" + reading + "\u{EE01}", addingStart: true)
    }

    /// Loads the prompt into sequence 0 and returns its length and the batch index of its last token.
    private func start(left: String, reading: String) throws -> (length: Int, last: Int32) {
        let prompt = try prompt(left: left, reading: reading)
        llama_memory_clear(memory, false)
        let indices = try run(prompt.enumerated().map { ($1, $0, 0, $0 == prompt.count - 1) })
        return (prompt.count, indices.last!)
    }

    /// Likely spellings of `reading`, only in kanji.
    private func generate(left: String, reading: String) throws -> [String] {
        let (length, last) = try start(left: left, reading: reading)
        let first = try logits(last)
        var outputs = first.indices.sorted { first[$0] > first[$1] }.prefix(Self.branches).map { [llama_token($0)] }
        var active = outputs.indices.filter { isUsable[Int(outputs[$0][0])] }
        var finished = [Int]()
        for branch in active { llama_memory_seq_cp(memory, 0, llama_seq_id(branch + 1), -1, -1) }
        for step in 0..<Self.maxWordTokens - 1 where !active.isEmpty {
            let indices = try run(active.map { (outputs[$0][step], length + step, $0 + 1, true) })
            var remaining = [Int]()
            for (branch, index) in zip(active, indices) {
                let values = try logits(index)
                let next = llama_token(values.indices.max { values[$0] < values[$1] }!)
                if next == end { finished.append(branch) }
                guard next != end, isUsable[Int(next)] else { continue }
                outputs[branch].append(next)
                remaining.append(branch)
            }
            active = remaining
        }
        var result = [String]()
        for index in finished.sorted() {
            if let text = decode(outputs[index]), !result.contains(text) { result.append(text) }
        }
        return result
    }

    /// Scores unrelated outputs together, in as few passes as fit.
    private func score(_ items: [(left: String, reading: String, output: String)]) throws -> [Float] {
        var scores = [Float]()
        var entries = [(token: llama_token, position: Int, sequence: Int, output: Bool)]()
        var targets = [[llama_token]]()
        func flush() throws {
            guard !entries.isEmpty else { return }
            llama_memory_clear(memory, false)
            var outputs = zip(try run(entries), entries).filter { $1.output }.map(\.0)[...]
            for tokens in targets {
                scores.append(try zip(tokens, outputs).reduce(0) { $0 + Self.logProbability($1.0, in: try logits($1.1)) })
                outputs = outputs.dropFirst(tokens.count)
            }
            entries = []
            targets = []
        }
        for item in items {
            let prompt = try prompt(left: item.left, reading: item.reading)
            let tokens = try encode(item.output)
            if entries.count + prompt.count + tokens.count > Self.batchTokens || targets.count == Self.branches + 2 { try flush() }
            entries += (prompt + tokens).enumerated().map { ($1, $0, targets.count, $0 >= prompt.count - 1) }
            targets.append(tokens + [end])
        }
        try flush()
        return scores
    }

    /// Like `score(left:reading:outputs:)`, for more or longer outputs than fit in one pass.
    private func scoreAll(left: String, reading: String, outputs: [String]) throws -> [Float] {
        let room = Self.batchTokens - (try prompt(left: left, reading: reading).count)
        var scores = [Float](), group = [String](), used = 0
        for output in outputs {
            let count = try encode(output).count
            if !group.isEmpty, used + count > room || group.count == Self.branches + 1 {
                scores += try score(left: left, reading: reading, outputs: group)
                group = []
                used = 0
            }
            group.append(output)
            used += count
        }
        return try scores + score(left: left, reading: reading, outputs: group)
    }

    private func score(left: String, reading: String, outputs: [String]) throws -> [Float] {
        let (length, last) = try start(left: left, reading: reading)
        let first = try logits(last)
        let tokens = try outputs.map { try encode($0) + [end] }
        var scores = tokens.map { Self.logProbability($0[0], in: first) }
        var entries = [(token: llama_token, position: Int, sequence: Int, output: Bool)]()
        var targets = [(output: Int, token: llama_token)]()
        for (output, tokens) in tokens.enumerated() {
            llama_memory_seq_cp(memory, 0, llama_seq_id(output + 1), -1, -1)
            for index in tokens.indices.dropLast() {
                entries.append((tokens[index], length + index, output + 1, true))
                targets.append((output, tokens[index + 1]))
            }
        }
        for (index, target) in zip(try run(entries), targets) {
            scores[target.output] += Self.logProbability(target.token, in: try logits(index))
        }
        return scores
    }
}
