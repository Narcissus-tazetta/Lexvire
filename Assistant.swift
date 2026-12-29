import AppKit
import Carbon
import os

/// Follows the frontmost app and, while Apple's candidate window is open, marks the candidate the model prefers.
/// Nothing is read until a candidate window opens.
@MainActor
final class Assistant {
    private struct Shown {
        let proposal: ZenzRanker.Proposal
        let list: CandidateList
        let row: CandidateList.Row?
        let since: ContinuousClock.Instant
        /// The word is before the clause, where Apple's candidates cannot change it.
        var isEarlier: Bool { proposal.location < list.clause.location }
        var pair: Refusals.Pair { .init(word: proposal.word, replacement: proposal.replacement) }
    }

    /// A correction shown without Apple's candidates.
    private struct Offer {
        let correction: Correction
        let field: CandidateList.Field
        let isComposing: Bool
        let since = ContinuousClock.now
    }

    struct KeyUnavailable: LocalizedError { let errorDescription: String? = "ほかのアプリがTabキーを使っています" }

    var onFailure: ((Error) -> Void)?
    var onPermissionLost: (() -> Void)?
    var onAccept: ((Refusals.Pair) -> Void)?
    var onRefuse: ((Refusals.Pair) -> Void)?
    /// Whether text is corrected without asking once it has been confirmed.
    var correctsAutomatically: Bool
    /// The user put back what had been corrected.
    var onRevert: ((Refusals.Pair) -> Void)?
    var excluded: Set<String> { didSet { if excluded != oldValue { attach(NSWorkspace.shared.frontmostApplication) } } }

    /// Says at which step choosing failed, never what the text was.
    private let log = Logger(subsystem: "com.sakana.lexvire", category: "accept")
    private let engine: Engine
    private let overlay = Overlay()
    private let keys = KeyHold()
    private lazy var key = AcceptKey { [weak self] in self?.accept() }
    private var typing: Typing?
    /// The last automatic changes, at their places in the whole field.
    private var corrected = [Correction.Change]()
    private var activation: NSObjectProtocol?
    private var observer: AXObserver?
    private var application: Element?
    private var pid: pid_t = 0
    private var panel: Element?
    private var shown: Shown?
    private var offer: Offer?
    private var changed = false
    /// The value of `typing.count` when the user last stopped typing.
    private var pausedAt: Int?
    private var refreshing = false
    private var applying = false
    /// Apps that did not expose their text even after being asked to.
    private var unreadable = Set<pid_t>()
    /// Increases whenever the panel or app changes, so work started for the previous one can stop.
    private var session = 0

    init(engine: Engine, excluded: Set<String>, correctsAutomatically: Bool) {
        self.correctsAutomatically = correctsAutomatically
        self.engine = engine
        self.excluded = excluded
        activation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.attach(NSWorkspace.shared.frontmostApplication) }
        }
        attach(NSWorkspace.shared.frontmostApplication)
        startTyping()
    }

    func stop() {
        typing?.stop()
        typing = nil
        if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
        activation = nil
        attach(nil)
    }

    // MARK: - Watching

    private func attach(_ target: NSRunningApplication?) {
        close()
        typing?.reset()
        corrected = []
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        application = nil
        guard let target, target.processIdentifier != getpid(), !excluded.contains(target.bundleIdentifier ?? "") else { return }
        // Without the permission every request fails quietly.
        guard AXIsProcessTrusted() else {
            onPermissionLost?()
            return
        }
        pid = target.processIdentifier
        let status = AXObserverCreate(pid, { _, element, name, context in
            MainActor.assumeIsolated {
                Unmanaged<Assistant>.fromOpaque(context!).takeUnretainedValue().received(name as String, Element(element))
            }
        }, &observer)
        guard status == .success, let observer else { return }
        let application = Element(application: pid)
        self.application = application
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        let session = session
        Task {
            // An app that has just launched refuses subscriptions for a moment.
            for _ in 0..<40 where session == self.session && self.observer === observer {
                if subscribe(application, kAXWindowCreatedNotification) != .cannotComplete { return }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    @discardableResult
    private func subscribe(_ element: Element, _ name: String) -> AXError {
        guard let observer else { return .failure }
        return AXObserverAddNotification(observer, element.raw, name as CFString, Unmanaged.passUnretained(self).toOpaque())
    }

    private func received(_ name: String, _ element: Element) {
        switch name {
        case kAXWindowCreatedNotification:
            guard Self.usesAppleJapanese else { return }
            if applying {
                panel = element
                return
            }
            close()
            panel = element
            changed = true
            typing?.candidatesOpened()
            // The model may have to be loaded; the text can be read meanwhile. A failure is reported by the request that follows.
            Task.detached(priority: .userInitiated) { [engine] in try? engine.prepare() }
            if !refreshing { Task { await refresh() } }
        case kAXUIElementDestroyedNotification:
            guard let panel, CFEqual(panel.raw, element.raw) else { return }
            if applying {
                self.panel = nil
            } else {
                let shown = shown
                close()
                if let shown, shown.since.duration(to: .now) >= .seconds(1) { Task { await checkRefusal(of: shown) } }
            }
        default:
            guard panel != nil, !applying else { return }
            changed = true
            if !refreshing { Task { await refresh() } }
        }
    }

    private static var usesAppleJapanese: Bool {
        guard let pointer = TISGetInputSourceProperty(TISCopyCurrentKeyboardInputSource().takeRetainedValue(), kTISPropertyInputSourceID)
        else { return false }
        return (Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String).hasPrefix("com.apple.inputmethod.Kotoeri")
    }

    private func close() {
        session += 1
        if let observer, let application, panel != nil {
            for name in [kAXValueChangedNotification, kAXSelectedTextChangedNotification] {
                AXObserverRemoveNotification(observer, application.raw, name as CFString)
            }
        }
        panel = nil
        changed = false
        applying = false
        dismiss()
    }

    /// Counts only if the text was confirmed as it was. Choosing another candidate or deleting the text says nothing about the suggestion.
    private func checkRefusal(of shown: Shown) async {
        guard let application else { return }
        let kept = await Task.detached(priority: .utility) {
            guard let now = CandidateList.position(application: application),
                  let (text, offset) = CandidateList.surroundings(of: now.selection, total: now.total, application: application) else { return false }
            let range = NSRange(location: shown.list.offset + shown.list.remaining.location - offset, length: shown.list.remaining.length)
            guard range.location >= 0, NSMaxRange(range) <= text.utf16.count else { return false }
            return (text as NSString).substring(with: range) == shown.list.remainingText
        }.value
        if kept { onRefuse?(shown.pair) }
    }

    private func dismiss() {
        shown = nil
        offer = nil
        key.isEnabled = false
        overlay.hide()
    }

    // MARK: - Proposing

    private func refresh() async {
        refreshing = true
        defer { refreshing = false }
        var attempts = 0
        var subscribed = -1
        var requested = false
        while changed, let panel, let application {
            changed = false
            let session = session
            let reading = await Task.detached(priority: .userInitiated) { CandidateList.read(application: application, panel: panel) }.value
            guard session == self.session else {
                attempts = 0
                requested = false
                continue
            }
            if case .unrelated = reading { return close() }
            if subscribed != session {
                subscribed = session
                for name in [kAXValueChangedNotification, kAXSelectedTextChangedNotification] { subscribe(application, name) }
                if subscribe(panel, kAXUIElementDestroyedNotification) == .invalidUIElement { return close() }
            }
            switch reading {
            case .unrelated: return
            case .incomplete, .noText:
                dismiss()
                if case .noText = reading, !requested {
                    requested = true
                    application.requestTextAccess()
                }
                attempts += 1
                // The window opens before it is filled; a browser needs up to a few seconds to expose its text.
                guard attempts < (unreadable.contains(pid) ? 5 : 60) else {
                    if case .noText = reading, unreadable.insert(pid).inserted { await explainUnreadable(panel) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(requested ? 100 : 5))
                if session == self.session { changed = true }
            case .ready(let list):
                attempts = 0
                unreadable.remove(pid)
                typing?.chooses(from: list.offset + list.clause.location)
                if let shown, !(shown.isEarlier ? list.text : list.remainingText).contains(shown.proposal.word) { dismiss() }
                do {
                    let typed = typedText(typing?.parts ?? [], until: list.offset + NSMaxRange(list.remaining), offset: list.offset).last
                    // Not on every key, because it takes as long again as the rest.
                    let isSettled = typing?.hasPressedSpace == true || pausedAt == typing?.count
                    let proposal = try await Task.detached(priority: .userInitiated) { [engine] () -> ZenzRanker.Proposal? in
                        if let proposal = try engine.proposal(for: list.text, range: list.remaining,
                                                              clause: list.clauseReading.map { (list.clause, $0) }, typed: typed) { return proposal }
                        if isSettled, let typed, let proposal = try engine.proposal(for: list.text, range: list.remaining, typed: typed) { return proposal }
                        guard let earlier = list.earlier else { return nil }
                        // The IME may confirm the first half of a name while the second is still being converted.
                        let whole = NSRange(location: earlier.location, length: NSMaxRange(list.remaining) - earlier.location)
                        if let proposal = try engine.proposal(for: list.text, range: whole, clause: nil, typed: typed), proposal.location < list.clause.location { return proposal }
                        return try engine.proposal(for: list.text, range: earlier, clause: nil, typed: typed)
                    }.value
                    guard session == self.session, !changed else { continue }
                    show(proposal, in: list)
                } catch {
                    stop()
                    onFailure?(error)
                    return
                }
            }
        }
    }

    /// Said once for each app, because otherwise nothing tells a missing suggestion from a sentence that needs none.
    private func explainUnreadable(_ panel: Element) async {
        guard let frame = panel.frame else { return }
        let message = "このアプリの文章を読めないため、おすすめを出せません"
        let session = session
        overlay.attach(message, to: frame, clause: nil, showsKey: false, label: message)
        try? await Task.sleep(for: .seconds(4))
        if session == self.session { overlay.hide() }
    }

    private func show(_ proposal: ZenzRanker.Proposal?, in list: CandidateList) {
        guard let proposal else { return dismiss() }
        let inClause = proposal.location >= list.clause.location && list.clauseText.contains(proposal.word)
        let row = inClause ? list.row(for: proposal) : nil
        let since = shown?.proposal.word == proposal.word && shown?.proposal.replacement == proposal.replacement ? shown!.since : .now
        shown = Shown(proposal: proposal, list: list, row: row, since: since)
        let label = "おすすめ: \(row?.title ?? proposal.replacement)、Tabで選択"
        if let row, list.frame.insetBy(dx: -1, dy: -1).contains(row.frame) {
            overlay.mark(row.frame, in: list.frame, label: label)
        } else {
            let text = inClause ? list.clauseText.replacingOccurrences(of: proposal.word, with: proposal.replacement)
                : "\(proposal.word) → \(proposal.replacement)"
            overlay.attach(row?.title ?? text, to: list.frame, clause: list.clauseFrame, showsKey: true, label: label)
        }
        key.isEnabled = true
        if !key.isEnabled {
            stop()
            onFailure?(KeyUnavailable())
        }
    }

    // MARK: - Accepting

    private func accept() {
        if let offer { return accept(offer) }
        guard let shown, let application, panel != nil, !applying else {
            log.notice("Tab ignored: suggestion \(self.shown != nil), candidates \(self.panel != nil), busy \(self.applying)")
            return
        }
        dismiss()
        // While these are only guesses, Escape closes them and leaves the text, so the usual way does not work.
        if shown.list.isGuess, typing?.hasPressedSpace == false {
            typing?.reset()
            Task { await replaceGuess(shown, application: application) }
            return
        }
        applying = true
        let session = session
        let pid = pid
        keys.begin()
        Task {
            let found = await choose(shown, application: application, session: session)
            log.notice("candidates: replaced \(found), name \(shown.proposal.isName), confirmed part \(shown.isEarlier), row \(shown.row != nil), app \(pid)")
            // Replacing confirms the text, and later positions have moved.
            typing?.reset()
            deliver(to: pid)
            guard session == self.session else { return }
            applying = false
            let frame = panel?.frame ?? shown.list.frame
            // Whatever is open now was left by the selection, so do not propose again until the next window.
            close()
            guard !found else {
                onAccept?(shown.pair)
                return
            }
            let failed = self.session
            let message = shown.proposal.isName || shown.isEarlier ? "置き換えられませんでした" : "Appleの候補に見つかりませんでした"
            overlay.attach(message, to: frame, clause: shown.list.clauseFrame, showsKey: false, label: message)
            try? await Task.sleep(for: .seconds(1.5))
            if failed == self.session { overlay.hide() }
        }
    }

    private func replaceGuess(_ shown: Shown, application: Element) async {
        var isDone = false
        if let field = await field(in: application),
           let correction = Correction(of: field.text, at: shown.list.offset + shown.proposal.location - field.offset, pair: shown.pair) {
            isDone = await apply(correction, to: field, isComposing: true, application: application)
        }
        close()
        if isDone { onAccept?(shown.pair) } else { notify("置き換えられませんでした", at: shown.list.frame, label: "置き換えられませんでした") }
    }

    /// Lets the IME itself make the change, so the text stays unconfirmed and the choice is learned as usual.
    /// Returns false when that is not possible.
    private func choose(_ shown: Shown, application: Element, session: Int) async -> Bool {
        func read() async -> CandidateList? {
            guard let panel else { return nil }
            let reading = await Task.detached(priority: .userInitiated) { CandidateList.read(application: application, panel: panel) }.value
            guard case .ready(let list) = reading else { return nil }
            return list
        }
        /// Presses a key and waits until the text or the clause has changed.
        func press(_ key: Int, from list: CandidateList) async -> CandidateList? {
            guard session == self.session, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
            post(key)
            for _ in 0..<25 {
                try? await Task.sleep(for: .milliseconds(8))
                guard session == self.session else { return nil }
                if let next = await read(), next.clause != list.clause || next.clauseText != list.clauseText { return next }
            }
            return nil
        }

        guard var list = await read(), session == self.session, list.remainingText == shown.list.remainingText else { return true }
        if shown.isEarlier {
            return await replace(shown.proposal, at: shown.list.offset + shown.proposal.location, in: list, application: application)
        }
        if shown.proposal.isName || shown.proposal.isFromReading, !(list.clauseText.contains(shown.proposal.word) && list.row(for: shown.proposal) != nil) {
            return await replace(shown.proposal, in: list, application: application)
        }
        for _ in 0..<10 where !list.clauseText.contains(shown.proposal.word) {
            guard let next = await press(kVK_RightArrow, from: list), next.clause.location > list.clause.location else { return false }
            list = next
        }
        guard list.clauseText.contains(shown.proposal.word) else { return false }

        // The window lists only its first rows until the selection moves past them.
        let start = list.clauseText
        var moves = 0
        while moves < 30 {
            if let row = list.row(for: shown.proposal) {
                // The window closes while the press is being answered, so its status says nothing about success.
                await Task.detached(priority: .userInitiated) { row.element.press() }.value
                return true
            }
            guard let next = await press(kVK_DownArrow, from: list) else { break }
            // Past the last candidate the IME may start changing where the clause ends.
            list = next
            moves += 1
            if CandidateList.applies(shown.proposal, to: list.clauseText) { return true }
            if list.clauseText == start { return false }
        }
        while moves > 0, list.clauseText != start, let previous = await press(kVK_UpArrow, from: list) {
            list = previous
            moves -= 1
        }
        return false
    }

    /// Cancels the composition and enters it again, confirmed, with the name in place.
    /// Neither AX writes nor typing into the composition work in every app.
    /// `earlier` is the position in the field of a word that is already confirmed.
    private func replace(_ proposal: ZenzRanker.Proposal, at earlier: Int? = nil, in list: CandidateList, application: Element) async -> Bool {
        func position() async -> (selection: NSRange, total: Int)? { await self.position(in: application) }
        let pid = pid
        // Escape cannot be undone, so have everything that may disappear before pressing it.
        guard let before = await position(), let (text, offset) = await Task.detached(priority: .userInitiated, operation: {
            CandidateList.surroundings(of: before.selection, total: before.total, application: application)
        }).value else { return false }
        if let earlier {
            let word = NSRange(location: earlier - offset, length: proposal.word.utf16.count)
            guard word.location >= 0, NSMaxRange(word) <= text.utf16.count, (text as NSString).substring(with: word) == proposal.word else { return false }
        }
        let start = list.offset + list.clause.location
        var current = before
        // The first Escape returns to kana, a later one removes them. One too many would reach the app itself.
        for _ in 0..<4 where current.selection.length > 0 || current.selection.location > start {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            let previous = current
            // Kana may be as long as the kanji it replaces, and VS Code does not show the end of the clause selection either.
            func content(_ place: (selection: NSRange, total: Int)) async -> String? {
                await Task.detached(priority: .userInitiated) {
                    CandidateList.surroundings(of: place.selection, total: place.total, application: application)?.text
                }.value
            }
            let shown = await content(previous)
            post(kVK_Escape, to: pid)
            var hasChanged = false
            for _ in 0..<40 where !hasChanged {
                try? await Task.sleep(for: .milliseconds(8))
                guard let next = await position() else { continue }
                current = next
                hasChanged = next.selection != previous.selection || next.total != previous.total
                if !hasChanged, let now = await content(next) { hasChanged = now != shown }
            }
            guard hasChanged else { return false }
        }
        // Apps may report the insertion point before the new length.
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(8))
            guard let next = await position() else { continue }
            let settled = next.selection == current.selection && next.total == current.total && next.total < before.total
            current = next
            if settled { break }
        }
        // VS Code reports a line break for an empty last line. Counting it would drop the last character of the composition.
        let left = await Task.detached(priority: .userInitiated) { [current] in
            CandidateList.surroundings(of: current.selection, total: current.total, application: application)
        }.value
        // It comes after the insertion point, unlike one the user has entered.
        let extra = left.map { $0.text.hasSuffix("\n") && current.selection.location - $0.offset < $0.text.utf16.count } == true && !text.hasSuffix("\n") ? 1 : 0
        let place = current.selection.location - offset, count = before.total - current.total + extra
        guard count > 0, place >= 0, place < text.utf16.count else { return false }
        // Too much is no reason to stop here: what has been removed must come back.
        let removed = NSRange(location: place, length: min(count, text.utf16.count - place))
        // The text is gone from the field now, so it must be entered again whatever has happened meanwhile.
        if let earlier, earlier < current.selection.location {
            let end = NSMaxRange(removed), rest = earlier - offset + proposal.word.utf16.count
            return await rewrite(text as NSString, from: earlier - offset, caret: removed.location, until: end,
                                 with: proposal.replacement + (text as NSString).substring(with: NSRange(location: rest, length: end - rest)),
                                 application: application, offset: offset)
        }
        let original = (text as NSString).substring(with: removed) as NSString
        let clause = min(max(0, start - current.selection.location), original.length)
        // The sentence may contain the word twice.
        let exact = NSRange(location: list.offset + proposal.location - current.selection.location, length: proposal.word.utf16.count)
        let isExact = exact.location >= 0 && NSMaxRange(exact) <= original.length && original.substring(with: exact) == proposal.word
        let word = isExact ? exact : original.range(of: proposal.word, range: NSRange(location: clause, length: original.length - clause))
        enter(word.location == NSNotFound ? original as String : original.replacingCharacters(in: word, with: proposal.replacement), into: pid)
        return word.location != NSNotFound
    }

    /// Deletes confirmed text from `caret` back to `start` and enters `replacement`. `text` is what the field contained before,
    /// and its part up to `end` comes back if the app did not delete as much as expected.
    private func rewrite(_ text: NSString, from start: Int, caret: Int, until end: Int, with replacement: String,
                         application: Element, offset: Int) async -> Bool {
        let pid = pid
        func begins(with expected: String) async -> Bool {
            await Task.detached(priority: .userInitiated) {
                guard let now = CandidateList.position(application: application) else { return false }
                return CandidateList.surroundings(of: now.selection, total: now.total, application: application)?.text.hasPrefix(expected) == true
            }.value
        }
        var reached = caret
        // One at first: if the text is still being converted after all, the key changes it in another way.
        // Then few at a time, because VS Code loses some when many arrive at once.
        var count = 1
        while reached > start {
            let next = text.substring(with: NSRange(location: start, length: reached - start)).suffix(count), goal = reached - next.utf16.count
            for _ in next { post(kVK_Delete, to: pid) }
            for _ in 0..<60 where reached > goal {
                try? await Task.sleep(for: .milliseconds(4))
                if let now = await position(in: application), now.selection.length == 0 { reached = now.selection.location - offset }
            }
            var isExpected = reached == goal
            if isExpected, count == 1 {
                isExpected = await begins(with: text.substring(to: goal))
                for _ in 0..<10 where !isExpected {
                    try? await Task.sleep(for: .milliseconds(8))
                    isExpected = await begins(with: text.substring(to: goal))
                }
            }
            guard isExpected else {
                // Nothing that has to come back is missing yet.
                if count == 1, end == caret { return false }
                // Late keys must not take away what is entered next.
                try? await Task.sleep(for: .milliseconds(200))
                if let now = await position(in: application) { reached = now.selection.location - offset }
                break
            }
            count = 8
        }
        let isComplete = reached == start
        let rest = min(max(0, reached), end)
        enter(isComplete ? replacement : text.substring(with: NSRange(location: rest, length: end - rest)), into: pid)
        return isComplete
    }

    private func position(in application: Element) async -> (selection: NSRange, total: Int)? {
        await Task.detached(priority: .userInitiated) { CandidateList.position(application: application) }.value
    }

    private func deliver(to pid: pid_t) {
        for event in keys.end(deliveringTo: pid) {
            if let event = NSEvent(cgEvent: event) { typing?.observe(event) }
        }
    }

    // MARK: - Correcting confirmed text

    private func startTyping() {
        let typing = Typing { [weak self] typed in
            guard let application = self?.application else { return nil }
            return await Task.detached(priority: .userInitiated) { CandidateList.start(of: typed, application: application) }.value
        }
        typing.onStart = { [weak self] in
            guard let self, application != nil else { return }
            // Loading takes longer than the user waits after confirming.
            Task.detached(priority: .userInitiated) { [engine] in try? engine.prepare() }
        }
        typing.onKey = { [weak self] in self?.leaveOffer() }
        typing.onPause = { [weak self] parts, length in Task { await self?.review(parts, length: length) } }
        typing.onConfirm = { [weak self] parts, length, isCertain in
            Task { await self?.correct(parts, length: length, isCertain: isCertain) }
        }
        typing.onUndo = { [weak self] in Task { await self?.checkUndo() } }
        self.typing = typing
    }

    private func field(in application: Element) async -> CandidateList.Field? {
        await Task.detached(priority: .userInitiated) { CandidateList.field(in: application) }.value
    }

    /// What was typed in `parts` and not chosen by the user, in the coordinates of the text in `field`.
    private func ranges(of parts: [Typing.Part], length: Int, in field: CandidateList.Field) -> [NSRange] {
        let position = field.selection.location, offset = field.offset, caret = position - offset, text = field.text as NSString
        return parts.enumerated().compactMap { index, part -> NSRange? in
            guard let start = part.start else { return nil }
            let next = parts[(index + 1)...].lazy.compactMap(\.start).first ?? position
            let from = max(start, position - length, offset), to = min(part.chosenFrom ?? next, next, position)
            return to > from ? NSRange(location: from - offset, length: to - from) : nil
        }.filter { range in
            // Deleting back over a line break could undo more than text, such as a list item.
            caret <= text.length && caret - range.location <= 120
                && text.rangeOfCharacter(from: .newlines, range: NSRange(location: range.location, length: caret - range.location)).location == NSNotFound
        }
    }

    /// What the keys say about the text up to `end`, in the coordinates of a text that starts at `offset`.
    private func typedText(_ parts: [Typing.Part], until end: Int, offset: Int) -> [TypedText] {
        var known = [(start: Int, reading: String?)]()
        for part in parts {
            let reading = part.romaji.reading
            if let start = part.start { known.append((start, reading)) } else if let last = known.last {
                known[known.count - 1].reading = last.reading.flatMap { first in reading.map { first + $0 } }
            }
        }
        return known.indices.compactMap { index in
            let start = known[index].start, stop = index + 1 < known.count ? known[index + 1].start : end
            guard let reading = known[index].reading, start >= offset, stop > start, stop <= end else { return nil }
            return TypedText(range: NSRange(location: start - offset, length: stop - start), reading: reading)
        }
    }

    private func correction(of field: CandidateList.Field, in ranges: [NSRange], typed: [TypedText], accepting level: Correction.Level) async -> Correction? {
        do {
            let correction = try await Task.detached(priority: .userInitiated) { [engine] in
                try Correction(of: field.text, in: ranges, typed: typed, accepting: level, engine: engine)
            }.value
            return correction.changes.isEmpty ? nil : correction
        } catch {
            stop()
            onFailure?(error)
            return nil
        }
    }

    /// The user has stopped in the middle of a composition. Only what is clearly wrong is worth pointing out, as the sentence may go on.
    private func review(_ parts: [Typing.Part], length: Int) async {
        guard let application, let typing, !applying else { return }
        let count = typing.count
        pausedAt = count
        guard panel == nil else {
            changed = true
            if !refreshing { await refresh() }
            return
        }
        guard let field = await field(in: application), field.selection.length == 0,
              let correction = await correction(of: field, in: ranges(of: parts, length: length, in: field),
                                                typed: typedText(parts, until: field.selection.location, offset: field.offset), accepting: .certain),
              typing.count == count, self.application?.raw == application.raw else { return }
        await offer(Offer(correction: correction, field: field, isComposing: true), application: application)
    }

    private func correct(_ parts: [Typing.Part], length: Int, isCertain: Bool) async {
        guard let application, let typing, !applying else { return }
        let count = typing.count
        // The app is still handling the key. The text counts once it has stayed the same.
        var settled: CandidateList.Field?
        // WebKit takes about 200 ms to say that nothing is being converted any more.
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(12))
            guard typing.count == count, self.application?.raw == application.raw else { return }
            let now = await field(in: application).flatMap { $0.isConfirmed(ifUnknown: isCertain) ? $0 : nil }
            if let now, now == settled { break }
            settled = now
        }
        guard let field = settled else { return }
        let ranges = ranges(of: parts, length: length, in: field), typed = typedText(parts, until: field.selection.location, offset: field.offset)
        if correctsAutomatically, let correction = await correction(of: field, in: ranges, typed: typed, accepting: .automatic) {
            guard typing.count == count else { return }
            typing.reset()
            guard !applying, panel == nil, await apply(correction, to: field, isComposing: false, application: application) else { return }
            await explain(correction, offset: field.offset, application: application)
            // Something less certain may be left, which would hide the message.
            try? await Task.sleep(for: .seconds(2))
            guard typing.count == count, self.application?.raw == application.raw, !applying, panel == nil,
                  let now = await self.field(in: application), now.selection.length == 0, now.offset == field.offset, now.text == correction.text,
                  let rest = await self.correction(of: now, in: correction.ranges, typed: correction.typed, accepting: .suggested),
                  typing.count == count else { return }
            await offer(Offer(correction: rest, field: now, isComposing: false), application: application)
        } else {
            let correction = await correction(of: field, in: ranges, typed: typed, accepting: .suggested)
            guard typing.count == count else { return }
            typing.reset()
            guard let correction, !applying, panel == nil else { return }
            await offer(Offer(correction: correction, field: field, isComposing: false), application: application)
        }
    }

    /// Returns false, with the text as it was, if the field no longer is what the correction was made for.
    private func apply(_ correction: Correction, to field: CandidateList.Field, isComposing: Bool, application: Element) async -> Bool {
        guard let start = correction.changes.first?.location,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == application.pid else { return false }
        applying = true
        keys.begin()
        var isDone = false
        var now = await self.field(in: application)
        if isComposing, now?.hasSameText(as: field) == true {
            // Text being converted belongs to the IME, so confirm it first.
            post(kVK_Return, to: application.pid)
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(12))
                now = await self.field(in: application)
                if now?.marked ?? 0 == 0 { break }
            }
            // Apps that do not say when it is confirmed need a moment, too.
            try? await Task.sleep(for: .milliseconds(30))
            now = await self.field(in: application)
        }
        if let now, now.isConfirmed(ifUnknown: true), now.hasSameText(as: field) {
            let caret = field.selection.location - field.offset
            let end = caret + correction.text.utf16.count - field.text.utf16.count
            isDone = await rewrite(field.text as NSString, from: start, caret: caret, until: caret,
                                   with: (correction.text as NSString).substring(with: NSRange(location: start, length: end - start)),
                                   application: application, offset: field.offset)
        }
        log.notice("without candidates: replaced \(isDone), composing \(isComposing), text known \(now != nil), marked \(now?.marked ?? -1), same \(now?.hasSameText(as: field) == true)")
        applying = false
        deliver(to: application.pid)
        if isDone { corrected = correction.changes.map { .init(location: $0.location + field.offset, pair: $0.pair) } }
        return isDone
    }

    // MARK: - Offering without candidates

    private func offer(_ offer: Offer, application: Element) async {
        let first = offer.correction.changes[0], session = session, count = typing?.count
        let word = NSRange(location: first.location + offer.field.offset, length: first.pair.word.utf16.count)
        guard let frame = await frame(of: word, in: application), session == self.session, typing?.count == count, panel == nil, !applying else { return }
        self.offer = offer
        let message = offer.correction.summary
        overlay.attach(message, to: frame, clause: nil, showsKey: true, label: "おすすめ: \(message)、Tabで直す")
        key.isEnabled = true
        guard key.isEnabled else {
            stop()
            onFailure?(KeyUnavailable())
            return
        }
        Task {
            // Tab has its usual meaning again before long.
            try? await Task.sleep(for: .seconds(6))
            if self.offer?.since == offer.since { dismiss() }
        }
    }

    /// Any other key means that the offer was not wanted.
    private func leaveOffer() {
        guard let offer, !applying else { return }
        dismiss()
        if !offer.isComposing, offer.since.duration(to: .now) >= .seconds(1) {
            for change in offer.correction.changes { onRefuse?(change.pair) }
        }
    }

    private func accept(_ offer: Offer) {
        guard let application, !applying else { return }
        dismiss()
        typing?.reset()
        Task {
            if await apply(offer.correction, to: offer.field, isComposing: offer.isComposing, application: application) {
                for change in offer.correction.changes { onAccept?(change.pair) }
            } else if let frame = await frame(of: offer.field.selection, in: application) {
                notify("置き換えられませんでした", at: frame, label: "置き換えられませんでした")
            }
        }
    }

    private func frame(of range: NSRange, in application: Element) async -> CGRect? {
        await Task.detached(priority: .userInitiated) {
            guard let editor = application.focused else { return nil }
            return editor.bounds(of: range).flatMap { $0.width > 0 ? $0 : nil } ?? editor.frame
        }.value
    }

    private func notify(_ message: String, at frame: CGRect, label: String) {
        guard panel == nil, offer == nil else { return }
        let session = session
        overlay.attach(message, to: frame, clause: nil, showsKey: false, label: label)
        Task {
            try? await Task.sleep(for: .seconds(2))
            if session == self.session, shown == nil, offer == nil { overlay.hide() }
        }
    }

    /// Nothing may change without the user being told.
    private func explain(_ correction: Correction, offset: Int, application: Element) async {
        let last = correction.changes.last!
        // The app has not drawn the text yet.
        try? await Task.sleep(for: .milliseconds(30))
        guard let frame = await frame(of: NSRange(location: last.location + offset, length: last.pair.replacement.utf16.count), in: application) else { return }
        notify("直しました: \(correction.summary)", at: frame, label: "自動で直しました: \(correction.summary)")
    }

    private func checkUndo() async {
        guard let application, !corrected.isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(150))
        let changes = corrected
        let reverted = await Task.detached(priority: .utility) {
            changes.filter { application.focused?.text(in: NSRange(location: $0.location, length: $0.pair.word.utf16.count)) == $0.pair.word }
        }.value
        guard !reverted.isEmpty else { return }
        corrected = []
        for change in reverted { onRevert?(change.pair) }
    }

    private func enter(_ text: String, into pid: pid_t) {
        var units = [UniChar]()
        func send() {
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
                event.flags = []
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                event.postToPid(pid)
            }
            units = []
        }
        // One event carries at most 20 UTF-16 units.
        for character in text {
            if units.count + character.utf16.count > 20 { send() }
            units += character.utf16
        }
        if !units.isEmpty { send() }
    }

    private func post(_ key: Int, to target: pid_t? = nil) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down)!
            // Otherwise it carries whatever modifiers are held at the moment.
            event.flags = []
            event.postToPid(target ?? pid)
        }
    }
}
