import AppKit
import Carbon

/// Follows key presses to know when Japanese text has been confirmed and how it is read. The reading is forgotten once the text has been looked at.
@MainActor
final class Typing {
    /// Text typed without choosing a candidate in between.
    struct Part {
        /// Where the insertion point was in the field, unknown if the app did not say.
        var start: Int?
        /// The clause whose candidates the user looked at. From there on the spelling is the user's own choice.
        var chosenFrom: Int?
        var romaji = Romaji()
    }

    var onStart: (() -> Void)?
    /// Any key but Tab, or a click.
    var onKey: (() -> Void)?
    var onPause: ((_ parts: [Part], _ length: Int) -> Void)?
    /// `isCertain` is false when Return may only have closed the candidates.
    var onConfirm: ((_ parts: [Part], _ length: Int, _ isCertain: Bool) -> Void)?
    var onUndo: (() -> Void)?

    /// Increases with every key, so work started after one can tell whether another has followed.
    private(set) var count = 0
    /// Stays until the text has been looked at, so whatever is typed too fast for that is looked at with the next confirmation.
    private(set) var parts = [Part]()
    /// Kana need at least one key each, so no more characters than this can be new.
    private var length = 0
    private var isComposing = false
    /// The candidates on screen are for a clause the user is converting, not guesses made while typing.
    private(set) var hasPressedSpace = false
    private var hasCandidates = false
    private var startsPart = true
    private var monitor: Any?
    private let start: (_ typed: String) async -> Int?

    /// `start` tells where the composition begins that the typed character has just opened.
    init(start: @escaping (_ typed: String) async -> Int?) {
        self.start = start
        // Only sees keys the user presses, not those sent straight to an app.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.observe(event) }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        reset()
    }

    /// Forgets the text in progress.
    func reset() {
        parts = []
        length = 0
        isComposing = false
        hasPressedSpace = false
        hasCandidates = false
        startsPart = true
    }

    func candidatesOpened() { if hasPressedSpace { hasCandidates = true } }

    /// The candidates of the clause at `location` are on screen. Before Space they are only the IME's guesses while typing.
    func chooses(from location: Int) {
        guard hasPressedSpace, !parts.isEmpty else { return }
        parts[parts.count - 1].chosenFrom = min(parts[parts.count - 1].chosenFrom ?? .max, location)
    }

    func observe(_ event: NSEvent) {
        count += 1
        if event.type != .keyDown || Int(event.keyCode) != kVK_Tab { onKey?() }
        guard event.type == .keyDown else { return reset() }
        if event.modifierFlags.contains(.command) {
            if event.charactersIgnoringModifiers == "z", !event.modifierFlags.contains(.shift) { onUndo?() }
            return reset()
        }
        followReading(event)
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            isComposing = hasCandidates
            hasPressedSpace = false
            hasCandidates = false
            startsPart = true
            if !parts.isEmpty { onConfirm?(parts, length, !isComposing) }
        case kVK_Space:
            guard isComposing else { return }
            hasPressedSpace = true
            // Typing on after a conversion confirms it.
            startsPart = true
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown:
            // The insertion point has moved away from the text.
            if !isComposing { reset() }
        default:
            guard !event.modifierFlags.contains(.control), let typed = event.characters, let character = typed.unicodeScalars.first,
                  character.value > 0x20, character.value != 0x7F, !(0xF700...0xF8FF).contains(character.value) else { return }
            if startsPart {
                guard Self.isJapanese else { return reset() }
                onStart?()
                isComposing = true
                hasPressedSpace = false
                hasCandidates = false
                startsPart = false
                parts.append(Part())
                if Self.isRomaji { parts[parts.count - 1].romaji.type(Character(character)) } else { parts[parts.count - 1].romaji.giveUp() }
                let index = parts.count - 1, count = count
                Task {
                    guard let start = await start(typed), parts.indices.contains(index), parts[index].start == nil, self.count - count < 3 else { return }
                    parts[index].start = start
                }
            }
            length += 1
            let count = count
            Task {
                try? await Task.sleep(for: .milliseconds(350))
                if self.count == count, isComposing, !hasPressedSpace { onPause?(parts, length) }
            }
        }
    }

    /// For the text being composed. The key that begins it is not included.
    private func followReading(_ event: NSEvent) {
        guard isComposing, !startsPart || hasPressedSpace, !parts.isEmpty else { return }
        let last = parts.count - 1
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space, kVK_Tab: return
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            // After Space they only move between clauses and candidates.
            if !hasPressedSpace { parts[last].romaji.giveUp() }
        case kVK_Delete:
            if hasPressedSpace { parts[last].romaji.giveUp() } else { parts[last].romaji.deleteBackward() }
        default:
            // Typing on after a conversion begins a new part.
            let isText = event.modifierFlags.isDisjoint(with: [.control, .option]) && (event.characters?.unicodeScalars.first?.value).map { 0x20 < $0 && $0 < 0x7F } == true
            guard isText, let character = event.characters?.first else { return parts[last].romaji.giveUp() }
            if !startsPart { parts[last].romaji.type(character) }
        }
    }

    private static var isRomaji: Bool { inputSource?.contains(".RomajiTyping.") == true }
    private static var isJapanese: Bool { inputSource.map { $0.hasPrefix("com.apple.inputmethod.Kotoeri") && $0.hasSuffix("Japanese") } ?? false }

    private static var inputSource: String? {
        guard let pointer = TISGetInputSourceProperty(TISCopyCurrentKeyboardInputSource().takeRetainedValue(), kTISPropertyInputSourceID)
        else { return nil }
        return Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
    }
}
