import AppKit
import BurrowCore
import Observation
import SwiftUI

/// Records the next key combination pressed in Burrow's windows. Shared, so
/// the recording state survives SwiftUI rebuilding the field.
@MainActor @Observable
final class HotkeyRecorder {
    static let shared = HotkeyRecorder()

    /// Which field is recording, if any.
    private(set) var recordingID: String?
    /// Why the last attempt was rejected, for the field that made it.
    private(set) var problem: (id: String, message: String)?

    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var onRecord: ((String) -> Void)?
    @ObservationIgnored var logs: LogStore?

    func start(_ id: String, onRecord: @escaping (String) -> Void) {
        stop()
        recordingID = id
        problem = nil
        self.onRecord = onRecord
        HotkeyCenter.shared.suspend()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event)
            return nil // Swallow the key press while recording.
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        onRecord = nil
        if recordingID != nil { HotkeyCenter.shared.resume(logs: logs) }
        recordingID = nil
    }

    private func handle(_ event: NSEvent) {
        guard let id = recordingID else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53, flags.isEmpty { // Escape alone cancels.
            stop()
            return
        }
        guard let key = Hotkey.key(forCode: event.keyCode) else {
            problem = (id, "That key can't be used")
            return
        }
        var modifiers: Hotkey.Modifiers = []
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }
        let candidate = Hotkey(modifiers: modifiers, key: key).description
        do {
            _ = try Hotkey(parsing: candidate)
            let onRecord = self.onRecord
            stop()
            onRecord?(candidate)
        } catch {
            problem = (id, "Add ctrl, opt or cmd")
        }
    }
}

/// Shows a hotkey and lets the user record or clear it.
struct HotkeyField: View {
    let id: String
    let value: String?
    let onChange: (String?) -> Void
    var failure: String?

    private var recorder: HotkeyRecorder { .shared }

    var body: some View {
        let recording = recorder.recordingID == id
        HStack {
            Text(recording ? "Press keys… (Esc cancels)" : display)
                .foregroundStyle(recording ? Color.accentColor : value == nil ? .secondary : .primary)
                .monospaced()
            Spacer()
            Button(recording ? "Cancel" : "Record") {
                if recording {
                    recorder.stop()
                } else {
                    recorder.start(id) { onChange($0) }
                }
            }
            if value != nil, !recording {
                Button("Clear") { onChange(nil) }
            }
        }
        if let problem = recorder.problem, problem.id == id {
            Text(problem.message).font(.caption).foregroundStyle(.orange)
        }
        if let failure {
            Label(failure, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
        }
    }

    private var display: String {
        guard let value else { return "None" }
        return (try? Hotkey(parsing: value))?.symbolString ?? "\(value) (invalid)"
    }
}
