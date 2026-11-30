import BurrowCore
import Carbon

/// System-wide hotkeys via Carbon's RegisterEventHotKey, which works without
/// Accessibility permission. Re-registered whenever the config changes.
@MainActor
final class HotkeyCenter {
    static let shared = HotkeyCenter()

    struct Binding {
        var hotkey: Hotkey
        /// Shown when registering fails, e.g. "Shop backend".
        var label: String
        var action: @MainActor () -> Void
    }

    /// Hotkeys macOS refused (usually taken by another app), by label.
    private(set) var failures: [String: String] = [:]
    private var registered: [EventHotKeyRef] = []
    private var actions: [UInt32: @MainActor () -> Void] = [:]
    private var bindings: [Binding] = []
    private var handler: EventHandlerRef?
    private var suspended = false

    private static let signature: OSType = 0x4252_5257 // "BRRW"

    func register(_ bindings: [Binding], logs: LogStore?) {
        self.bindings = bindings
        guard !suspended else { return }
        installHandlerIfNeeded()
        unregisterAll()
        failures = [:]

        for (index, binding) in bindings.enumerated() {
            let id = UInt32(index + 1)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(binding.hotkey.keyCode, Self.carbonModifiers(binding.hotkey.modifiers),
                                             EventHotKeyID(signature: Self.signature, id: id),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref {
                registered.append(ref)
                actions[id] = binding.action
            } else {
                let reason = status == eventHotKeyExistsErr ? "already used by another app" : "macOS refused it (\(status))"
                failures[binding.label] = "\(binding.hotkey.symbolString) is \(reason)"
                logs?.add(.warning, "Hotkey \(binding.hotkey.symbolString) for \(binding.label): \(reason)")
            }
        }
    }

    /// Stops listening while a new hotkey is being recorded, so pressing an
    /// existing one records it instead of triggering it.
    func suspend() {
        suspended = true
        unregisterAll()
    }

    func resume(logs: LogStore?) {
        suspended = false
        register(bindings, logs: logs)
    }

    private func unregisterAll() {
        for ref in registered { UnregisterEventHotKey(ref) }
        registered.removeAll()
        actions.removeAll()
    }

    fileprivate func fire(_ id: UInt32) {
        actions[id]?()
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
            guard status == noErr, hotKeyID.signature == HotkeyCenter.signature else { return OSStatus(eventNotHandledErr) }
            // Carbon delivers hotkey events on the main thread.
            MainActor.assumeIsolated { HotkeyCenter.shared.fire(hotKeyID.id) }
            return noErr
        }, 1, &eventType, nil, &handler)
    }

    private static func carbonModifiers(_ modifiers: Hotkey.Modifiers) -> UInt32 {
        var result: UInt32 = 0
        if modifiers.contains(.command) { result |= UInt32(cmdKey) }
        if modifiers.contains(.option) { result |= UInt32(optionKey) }
        if modifiers.contains(.control) { result |= UInt32(controlKey) }
        if modifiers.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }
}
