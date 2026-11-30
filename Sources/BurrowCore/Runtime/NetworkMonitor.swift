import Foundation
import Network

/// Reports when the Mac goes offline, comes back, or switches network
/// (Wi-Fi to Ethernet, VPN up or down). Updates are debounced, and only real
/// changes (reachability or the set of interfaces) are passed on.
@MainActor
public final class NetworkMonitor {
    private let monitor = NWPathMonitor()
    private let handler: @MainActor (_ available: Bool) -> Void
    private var lastSignature: String?
    private var debounce: Task<Void, Never>?

    public init(handler: @escaping @MainActor (_ available: Bool) -> Void) {
        self.handler = handler
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let signature = "\(available)|" + path.availableInterfaces.map { "\($0.name):\($0.type)" }.joined(separator: ",")
            Task { @MainActor in self?.update(available: available, signature: signature) }
        }
        monitor.start(queue: DispatchQueue(label: "Burrow network monitor"))
    }

    deinit {
        monitor.cancel()
    }

    private func update(available: Bool, signature: String) {
        // The first report is just the current state.
        guard let last = lastSignature else {
            lastSignature = signature
            return
        }
        guard signature != last else { return }
        lastSignature = signature
        debounce?.cancel()
        debounce = Task { [weak self] in
            // Networks settle for a moment after a change (DHCP, VPN routes).
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.handler(available)
        }
    }
}
