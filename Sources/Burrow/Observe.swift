import Observation

/// Runs an action at most once, however many times it's fired.
@MainActor
final class OneShot {
    private var action: (() -> Void)?

    init(_ action: @escaping () -> Void) {
        self.action = action
    }

    func fire() {
        let action = self.action
        self.action = nil
        action?()
    }
}

/// Runs `body` now and again every time an `@Observable` property it read changes.
/// Bridges Observation to AppKit code that isn't a SwiftUI view.
@MainActor
func trackChanges(_ body: @escaping @MainActor () -> Void) {
    withObservationTracking {
        body()
    } onChange: {
        // onChange fires before the new value is set; re-run on the next main turn.
        Task { @MainActor in trackChanges(body) }
    }
}
