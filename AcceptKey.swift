import Carbon

/// Takes over Tab system-wide, only while `isEnabled`.
@MainActor
final class AcceptKey {
    private let action: () -> Void
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    init(action: @escaping () -> Void) {
        self.action = action
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            MainActor.assumeIsolated { Unmanaged<AcceptKey>.fromOpaque(context!).takeUnretainedValue().action() }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    isolated deinit {
        isEnabled = false
        RemoveEventHandler(handler)
    }

    /// Stays false if the system refuses to hand over the key.
    var isEnabled: Bool {
        get { hotKey != nil }
        set {
            guard newValue != isEnabled else { return }
            if newValue {
                RegisterEventHotKey(UInt32(kVK_Tab), 0, EventHotKeyID(signature: 0x494D_4541, id: 1), GetApplicationEventTarget(), 0, &hotKey)
            } else {
                UnregisterEventHotKey(hotKey)
                hotKey = nil
            }
        }
    }
}
