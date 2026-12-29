import ApplicationServices
import Carbon

/// AXUIElement is an immutable reference that may be used from any thread.
struct Element: @unchecked Sendable {
    let raw: AXUIElement

    var pid: pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(raw, &pid)
        return pid
    }

    init(_ raw: AXUIElement) { self.raw = raw }

    init(application pid: pid_t) {
        raw = AXUIElementCreateApplication(pid)
        // A frozen app must not hold up typing elsewhere; the default is six seconds.
        AXUIElementSetMessagingTimeout(raw, 0.5)
    }

    private func value(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(raw, name as CFString, &value) == .success ? value : nil
    }

    func string(_ name: String) -> String? { value(name) as? String }
    func int(_ name: String) -> Int? { value(name) as? Int }
    var children: [Element]? { (value(kAXChildrenAttribute) as? [AXUIElement])?.map(Element.init) }

    var focused: Element? {
        guard let value = value(kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return Element(value as! AXUIElement)
    }

    var frame: CGRect? { value("AXFrame").flatMap(Self.rect) }

    var selection: NSRange? { range(kAXSelectedTextRangeAttribute) }
    /// Chromium does not provide it. WebKit counts from the start of the line instead of the field.
    var marked: NSRange? { range("AXTextInputMarkedRange") }

    private func range(_ name: String) -> NSRange? {
        var range = CFRange()
        guard let value = value(name), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private func parameterized(_ name: String, _ range: NSRange) -> CFTypeRef? {
        var range = CFRange(location: range.location, length: range.length)
        var value: CFTypeRef?
        return AXUIElementCopyParameterizedAttributeValue(raw, name as CFString, AXValueCreate(.cfRange, &range)!, &value) == .success ? value : nil
    }

    func text(in range: NSRange) -> String? { parameterized(kAXStringForRangeParameterizedAttribute, range) as? String }
    func bounds(of range: NSRange) -> CGRect? { parameterized(kAXBoundsForRangeParameterizedAttribute, range).flatMap(Self.rect) }

    private static func rect(_ value: CFTypeRef) -> CGRect? {
        var rect = CGRect.zero
        return CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetValue(value as! AXValue, .cgRect, &rect) ? rect : nil
    }

    func press() { AXUIElementPerformAction(raw, kAXPressAction as CFString) }

    /// Chromium builds its accessibility tree only on request. Electron takes the first name, Chrome the second,
    /// and Chrome reports an error even when the request works.
    func requestTextAccess() {
        if AXUIElementSetAttributeValue(raw, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success { return }
        AXUIElementSetAttributeValue(raw, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }
}

/// Apple's candidate window and the text being converted, in screen coordinates with the origin at the top left.
struct CandidateList: Sendable {
    struct Row: Sendable {
        let title: String
        let frame: CGRect
        let element: Element
    }

    enum Reading: Sendable {
        case ready(CandidateList)
        /// The window is not the IME's.
        case unrelated
        /// The IME has not filled the window, or the text has not caught up with it.
        case incomplete
        /// The app does not expose the text field.
        case noText
    }

    /// Text around the composition, and the clause the candidates are for.
    let text: String
    /// Where `text` starts in the whole field.
    let offset: Int
    let clause: NSRange
    /// The clause and what follows it in the composition.
    let remaining: NSRange
    let clauseFrame: CGRect?
    /// Nothing is selected, as while typing. VS Code never says otherwise.
    let isGuess: Bool
    let frame: CGRect
    let rows: [Row]

    var clauseText: String { (text as NSString).substring(with: clause) }
    var remainingText: String { (text as NSString).substring(with: remaining) }

    /// The part of the sentence before the clause. In a long sentence the IME confirms the beginning by itself while the rest is typed.
    var earlier: NSRange? {
        let before = NSRange(location: 0, length: clause.location)
        let stop = (text as NSString).rangeOfCharacter(from: CharacterSet(charactersIn: "。！？!?").union(.newlines), options: .backwards, range: before)
        let start = (text as NSString).rangeOfComposedCharacterSequence(
            at: max(stop.location == NSNotFound ? 0 : NSMaxRange(stop), clause.location - 40)).location
        return start < clause.location ? NSRange(location: start, length: clause.location - start) : nil
    }

    /// The katakana reading of the clause. Apple usually lists it as a candidate.
    var clauseReading: String? {
        let kana = Set(rows.map(\.title).filter { title in
            !title.isEmpty && title.unicodeScalars.allSatisfy { (0x3041...0x3096).contains($0.value) || (0x30A1...0x30F6).contains($0.value) || $0 == "ー" }
        }.map { String(String.UnicodeScalarView($0.unicodeScalars.map { (0x3041...0x3096).contains($0.value) ? Unicode.Scalar($0.value + 0x60)! : $0 })) })
        // Among the guesses made while typing, the only kana may be the reading of just the beginning.
        guard kana.count == 1, let reading = kana.first, ZenzRanker.isReading(reading, of: clauseText) else { return nil }
        return reading
    }

    /// The insertion point and the length of the whole field.
    static func position(application: Element) -> (selection: NSRange, total: Int)? {
        guard let editor = application.focused, let selection = editor.selection,
              let total = editor.int(kAXNumberOfCharactersAttribute) ?? editor.string(kAXValueAttribute)?.utf16.count else { return nil }
        return (selection, total)
    }

    /// Enough text around `selection` to contain any composition, and where it starts in the field.
    static func surroundings(of selection: NSRange, total: Int, application: Element) -> (text: String, offset: Int)? {
        guard let editor = application.focused else { return nil }
        let start = max(0, selection.location - 2000)
        let end = min(total, NSMaxRange(selection) + 2000)
        if end >= start, let part = editor.text(in: NSRange(location: start, length: end - start)), part.utf16.count == end - start {
            return (part, start)
        }
        return editor.string(kAXValueAttribute).map { ($0, 0) }
    }

    /// Where the composition begins that `typed` has just opened. The app may or may not have entered the character yet.
    static func start(of typed: String, application: Element) -> Int? {
        guard let editor = application.focused, let selection = editor.selection else { return nil }
        // The insertion point is at the end of what has just been opened.
        if let marked = editor.marked, marked.length > 0 { return max(0, selection.location - marked.length) }
        guard selection.location > 0, let last = editor.text(in: NSRange(location: selection.location - 1, length: 1)) else { return selection.location }
        let kana = ["a": "あ", "i": "い", "u": "う", "e": "え", "o": "お"]
        return last == typed || last == kana[typed] ? selection.location - 1 : selection.location
    }

    /// The text around the insertion point.
    struct Field: Equatable, Sendable {
        let selection: NSRange
        let text: String
        /// Where `text` starts in the whole field.
        let offset: Int
        /// The length of the text being converted. Some apps never tell.
        let marked: Int?

        func isConfirmed(ifUnknown isCertain: Bool) -> Bool { selection.length == 0 && marked.map { $0 == 0 } ?? isCertain }
        func hasSameText(as other: Field) -> Bool { selection == other.selection && text == other.text && offset == other.offset }
    }

    /// Nothing for a password.
    static func field(in application: Element) -> Field? {
        guard !IsSecureEventInputEnabled(), let editor = application.focused, editor.string(kAXSubroleAttribute) != kAXSecureTextFieldSubrole,
              let (selection, total) = position(application: application),
              let (text, offset) = surroundings(of: selection, total: total, application: application) else { return nil }
        return Field(selection: selection, text: text, offset: offset, marked: editor.marked?.length)
    }

    static func read(application: Element, panel: Element) -> Reading {
        guard !IsSecureEventInputEnabled() else { return .unrelated }
        // The window is announced before the IME puts the list in it.
        guard let list = panel.children?.first, let role = list.string(kAXRoleAttribute) else { return .incomplete }
        guard role == kAXListRole, panel.string(kAXTitleAttribute) ?? "" == "" else { return .unrelated }
        guard let frame = panel.frame, let items = list.children, !items.isEmpty else { return .incomplete }
        var rows = [Row]()
        for item in items {
            guard item.string(kAXRoleAttribute) == kAXButtonRole else { return .unrelated }
            guard let title = item.string(kAXTitleAttribute), let frame = item.frame else { return .incomplete }
            rows.append(Row(title: title, frame: frame, element: item))
        }
        guard let editor = application.focused, let selection = editor.selection else { return .noText }
        guard editor.string(kAXSubroleAttribute) != kAXSecureTextFieldSubrole else { return .unrelated }

        // Reading the whole value would copy the entire document on every key.
        let start = max(0, selection.location - 100)
        let end = NSMaxRange(selection) + 60
        var text: String, offset = start
        if let count = editor.int(kAXNumberOfCharactersAttribute), count >= NSMaxRange(selection),
           let part = editor.text(in: NSRange(location: start, length: min(count, end) - start)) {
            text = part
        } else if let whole = editor.string(kAXValueAttribute) {
            text = whole
            offset = 0
        } else {
            return .noText
        }
        // The composition is part of the field, so an empty one hides its text. VS Code does this unless its accessibility support is on.
        guard !text.isEmpty else { return .noText }
        let caret = NSMaxRange(selection) - offset
        guard caret <= text.utf16.count else { return .incomplete }

        // Once the user has pressed Space the IME selects the clause. Before that the insertion point is at its end.
        let clause: NSRange
        if selection.length > 0 {
            clause = NSRange(location: caret - selection.length, length: selection.length)
        } else {
            let before = (text as NSString).substring(to: caret)
            let titles = rows.map(\.title).filter { !$0.isEmpty }
            if let current = titles.filter(before.hasSuffix).max(by: { $0.count < $1.count }) {
                clause = NSRange(location: caret - current.utf16.count, length: current.utf16.count)
            } else {
                // VS Code keeps the insertion point at the end of the composition even then. The clause shows one of the listed candidates.
                let line = (before as NSString).lineRange(for: NSRange(location: caret, length: 0))
                let found = titles.filter { $0.count > 1 }.map { (before as NSString).range(of: $0, options: .backwards, range: line) }
                guard let last = found.filter({ $0.location != NSNotFound }).max(by: { ($0.length, $0.location) < ($1.length, $1.location) })
                else { return .incomplete }
                clause = last
            }
        }
        guard clause.location >= 0 else { return .incomplete }
        let clauseFrame = editor.bounds(of: NSRange(location: clause.location + offset, length: clause.length))
        let compositionEnd: Int
        if selection.length == 0 {
            compositionEnd = caret
        } else if let marked = editor.marked, marked.length > 0 {
            let line = (text as NSString).lineRange(for: NSRange(location: caret, length: 0)).location
            let start = marked.location - offset, end = NSMaxRange(marked) - offset
            // A composition has no line breaks.
            let isInLine = start < line || end < caret
            compositionEnd = min(text.utf16.count, max(caret, isInLine ? line + NSMaxRange(marked) : end))
        } else {
            // Without the marked range, confirmed text after the insertion point cannot be told apart from the composition.
            // Accepting never touches it, because the IME refuses to move there.
            let after = NSRange(location: caret, length: text.utf16.count - caret)
            let newline = (text as NSString).rangeOfCharacter(from: .newlines, range: after).location
            compositionEnd = newline == NSNotFound ? text.utf16.count : newline
        }
        let remaining = NSRange(location: clause.location, length: compositionEnd - clause.location)
        return .ready(CandidateList(text: text, offset: offset, clause: clause, remaining: remaining, clauseFrame: clauseFrame, isGuess: selection.length == 0, frame: frame, rows: rows))
    }

    /// The row that applies the proposal while changing the rest of the clause least.
    func row(for proposal: ZenzRanker.Proposal) -> Row? {
        let ideal = clauseText.replacingOccurrences(of: proposal.word, with: proposal.replacement)
        return rows.filter { Self.applies(proposal, to: $0.title) }
            .min { Self.changes($0.title, ideal) < Self.changes($1.title, ideal) }
    }

    static func applies(_ proposal: ZenzRanker.Proposal, to text: String) -> Bool {
        text.contains(proposal.replacement) && !text.contains(proposal.word)
    }

    private static func changes(_ first: String, _ second: String) -> Int {
        Array(first).difference(from: Array(second)).count
    }
}
