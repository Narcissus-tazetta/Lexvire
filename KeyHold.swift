import ApplicationServices

/// Holds back what the user types while a word is being replaced, and delivers it afterwards.
/// Otherwise those keys would land in the middle of the text that is being taken out and put back.
@MainActor
final class KeyHold {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var held = [CGEvent]()
    private var isHolding = false

    func begin() {
        isHolding = true
        guard tap == nil else { return }
        let keys = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.keyUp.rawValue)
        // Events sent straight to a process, like the ones that do the replacing, do not pass through here.
        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: keys, callback: { _, type, event, context in
            guard type == .keyDown || type == .keyUp else { return Unmanaged.passUnretained(event) }
            let taken = MainActor.assumeIsolated { Unmanaged<KeyHold>.fromOpaque(context!).takeUnretainedValue().take(event) }
            return taken ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { return }
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    /// Returns what was held.
    @discardableResult
    func end(deliveringTo pid: pid_t) -> [CGEvent] {
        isHolding = false
        guard let tap else { return [] }
        let delivered = held
        held = []
        for event in delivered { event.postToPid(pid) }
        // A key may already be on its way to the tap and would be lost if it closed now.
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !isHolding, self.tap === tap else { return }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFMachPortInvalidate(tap)
            self.tap = nil
            source = nil
        }
        return delivered
    }

    private func take(_ event: CGEvent) -> Bool {
        guard isHolding, let copy = event.copy() else { return false }
        held.append(copy)
        return true
    }
}
