import Foundation
import Observation

/// Connection state of a machine. Absent from ``TunnelManager/machineStates`` means idle.
public enum MachineState: Hashable, Sendable {
    case connecting
    case connected
    case failed(String)
}

/// State of a tunnel in an active project. Absent from ``TunnelManager/tunnelStates`` means inactive.
public enum TunnelState: Hashable, Sendable {
    case starting
    case up
    /// Not started because its port is taken: by another active tunnel,
    /// another program, or (for `-R`) something on the machine.
    case conflict(String)
    /// Tried and failed for another reason (connection, auth, ssh error).
    case failed(String)

    public var isProblem: Bool {
        switch self {
        case .conflict, .failed: true
        case .starting, .up: false
        }
    }
}

/// Summary of a project for the menu.
public enum ProjectStatus: Hashable, Sendable {
    case inactive
    case starting
    /// All enabled tunnels are up.
    case up
    /// Active, but some tunnels are in conflict or failed.
    case degraded(failed: Int, conflicts: Int, of: Int)
}

/// Turns "these projects are active" into running ssh forwards.
///
/// Every change (toggling a project, editing the config) just records the
/// new intent and calls `reconcile()`, which works out which forwards should
/// exist and adds or cancels forwards on each machine's ControlMaster until
/// reality matches. Passes are serialized; changes during a pass queue another.
@MainActor @Observable
public final class TunnelManager {
    public private(set) var activeProjectIDs: Set<EntityID> = []
    public private(set) var tunnelStates: [EntityID: TunnelState] = [:]
    public private(set) var machineStates: [EntityID: MachineState] = [:]
    public let logs: LogStore

    @ObservationIgnored private let configProvider: @MainActor () -> BurrowConfig
    @ObservationIgnored private let directory: ControlDirectory
    /// Answers ssh's login prompts; nil runs ssh in BatchMode (agent keys only).
    @ObservationIgnored public let auth: AuthCoordinator?
    @ObservationIgnored private var masters: [EntityID: ControlMaster] = [:]
    /// Forwards currently set up on a master, with the tunnels relying on each.
    @ObservationIgnored private var forwards: [ForwardKey: Set<EntityID>] = [:]
    @ObservationIgnored private var reconcileTask: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherPass = false
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    /// Active projects, earliest first. When two tunnels want the same port,
    /// the one that's already up, or else the earlier project's, keeps it.
    @ObservationIgnored private var activationOrder: [EntityID] = []

    /// One forward on one machine's connection.
    private struct ForwardKey: Hashable {
        var machineID: EntityID
        var kind: Tunnel.Kind
    }

    public init(
        logs: LogStore = LogStore(),
        directory: ControlDirectory = .default,
        auth: AuthCoordinator? = nil,
        config: @escaping @MainActor () -> BurrowConfig
    ) {
        self.logs = logs
        self.directory = directory
        self.auth = auth
        self.configProvider = config
        let sshPath = config().preferences.sshPath
        cleanupTask = Task { await Self.cleanUpStaleMasters(in: directory, sshPath: sshPath) }
    }

    // MARK: Intent

    public func isActive(_ projectID: EntityID) -> Bool {
        activeProjectIDs.contains(projectID)
    }

    public func setActive(_ projectID: EntityID, _ active: Bool) {
        if active {
            if activeProjectIDs.insert(projectID).inserted { activationOrder.append(projectID) }
        } else {
            activeProjectIDs.remove(projectID)
            activationOrder.removeAll { $0 == projectID }
        }
        requestReconcile()
    }

    public func toggle(_ projectID: EntityID) {
        setActive(projectID, !isActive(projectID))
    }

    /// Call when the config changed, so edits to active projects take effect.
    public func configDidChange() {
        requestReconcile()
    }

    /// Deactivates everything and closes every connection.
    public func shutdown() async {
        activeProjectIDs.removeAll()
        activationOrder.removeAll()
        requestReconcile()
        await waitUntilIdle()
    }

    /// Synchronous fallback for when the app can't wait (e.g. a forced quit).
    public func terminateNow() {
        for master in masters.values { master.terminateNow() }
        masters.removeAll()
    }

    /// Waits until no reconcile pass is running or queued. Mostly for tests.
    public func waitUntilIdle() async {
        while let task = reconcileTask {
            await task.value
        }
    }

    public func status(of project: Project) -> ProjectStatus {
        guard isActive(project.id) else { return .inactive }
        let states = project.tunnels.filter(\.enabled).map { tunnelStates[$0.id] }
        let failed = states.filter { if case .failed = $0 { true } else { false } }.count
        let conflicts = states.filter { if case .conflict = $0 { true } else { false } }.count
        if failed + conflicts > 0 { return .degraded(failed: failed, conflicts: conflicts, of: states.count) }
        if states.contains(where: { $0 != .up }) { return .starting }
        return .up
    }

    // MARK: Reconcile

    private func requestReconcile() {
        if reconcileTask != nil {
            needsAnotherPass = true
            return
        }
        reconcileTask = Task {
            await cleanupTask?.value
            repeat {
                needsAnotherPass = false
                await reconcile()
            } while needsAnotherPass
            reconcileTask = nil
        }
    }

    private func reconcile() async {
        let config = configProvider()
        // Projects deleted from the config can't stay active.
        activeProjectIDs = activeProjectIDs.filter { config.project($0) != nil }
        activationOrder = activationOrder.filter(activeProjectIDs.contains)

        // What should be running: each enabled tunnel of each active project,
        // grouped by the forward it needs. Identical tunnels in two projects
        // share one forward, since ssh can only hold it once per connection.
        var desired: [ForwardKey: [Tunnel]] = [:]
        var wanted: Set<EntityID> = []
        for project in config.projects where activeProjectIDs.contains(project.id) {
            for tunnel in project.tunnels where tunnel.enabled {
                wanted.insert(tunnel.id)
                if config.machine(tunnel.machineID) != nil {
                    desired[ForwardKey(machineID: tunnel.machineID, kind: tunnel.kind), default: []].append(tunnel)
                } else {
                    tunnelStates[tunnel.id] = .failed("No machine with id \"\(tunnel.machineID)\"")
                }
            }
        }

        // Masters whose machine was removed or edited are restarted from scratch.
        for (machineID, master) in masters where config.machine(machineID) != master.machine {
            await stopMaster(machineID, reason: config.machine(machineID) == nil ? "removed" : "settings changed")
        }

        // Cancel forwards no tunnel wants any more; update who uses the rest.
        for (key, users) in forwards {
            let stillWanted = Set(desired[key, default: []].map(\.id))
            if stillWanted.isEmpty {
                if let master = masters[key.machineID], master.isRunning {
                    await master.cancel(key.kind)
                    logs.add(.info, "Closed \(describe(key.kind))", machine: key.machineID)
                }
                forwards[key] = nil
            } else if stillWanted != users {
                forwards[key] = stillWanted
                for tunnelID in stillWanted { tunnelStates[tunnelID] = .up }
            }
        }
        for tunnelID in tunnelStates.keys where !wanted.contains(tunnelID) {
            tunnelStates[tunnelID] = nil
        }

        // Close connections nothing needs any more.
        let neededMachines = Set(desired.keys.map(\.machineID))
        for machineID in masters.keys where !neededMachines.contains(machineID) {
            await stopMaster(machineID, reason: nil)
        }
        for machineID in machineStates.keys where !neededMachines.contains(machineID) {
            machineStates[machineID] = nil
        }

        // Connect and add missing forwards. Machines are brought up in
        // parallel so a slow or unreachable host doesn't hold up the others.
        let missing = await withoutCollisions(desired.filter { forwards[$0.key] == nil }, config: config)
        let byMachine = Dictionary(grouping: missing, by: \.key.machineID)
        let sshPath = config.preferences.sshPath
        let connections = byMachine.compactMap { machineID, entries -> Task<Void, Never>? in
            guard let machine = config.machine(machineID) else { return nil }
            let pending = entries.sorted { $0.key.kind.listenPort < $1.key.kind.listenPort }
            return Task { await self.bringUp(machine, pending: pending, sshPath: sshPath) }
        }
        for connection in connections {
            await connection.value
        }
    }

    /// Connects one machine if needed, then adds its missing forwards in order.
    private func bringUp(_ machine: Machine, pending: [(key: ForwardKey, value: [Tunnel])], sshPath: String) async {
        let machineID = machine.id
        let master: ControlMaster
        if let existing = masters[machineID], existing.isRunning {
            master = existing
        } else {
            for (_, tunnels) in pending { for tunnel in tunnels { tunnelStates[tunnel.id] = .starting } }
            machineStates[machineID] = .connecting
            let fresh = ControlMaster(machine: machine, sshPath: sshPath, directory: directory, logs: logs, auth: auth)
            fresh.onUnexpectedExit = { [weak self, weak fresh] reason in
                guard let self, let fresh else { return }
                self.masterDied(fresh, reason: reason)
            }
            masters[machineID] = fresh
            do {
                try await fresh.start(directory: directory)
            } catch {
                masters[machineID] = nil
                machineStates[machineID] = .failed(error.description)
                for (_, tunnels) in pending {
                    for tunnel in tunnels { tunnelStates[tunnel.id] = .failed("Couldn't connect: \(error.description)") }
                }
                return
            }
            master = fresh
            machineStates[machineID] = .connected
        }

        for (key, tunnels) in pending {
            let names = tunnels.map(\.name).joined(separator: ", ")
            for tunnel in tunnels { tunnelStates[tunnel.id] = .starting }
            do {
                try await master.forward(key.kind)
                forwards[key] = Set(tunnels.map(\.id))
                for tunnel in tunnels { tunnelStates[tunnel.id] = .up }
                logs.add(.info, "Opened \(names): \(describe(key.kind))", machine: machineID)
            } catch {
                let problem = await forwardProblem(error, kind: key.kind, machine: machine)
                for tunnel in tunnels { tunnelStates[tunnel.id] = problem }
                logs.add(problem == .failed(error.description) ? .error : .warning,
                         "\(names) didn't start: \(error.description)", machine: machineID)
            }
        }
    }

    // MARK: Collisions

    /// Drops forwards that can't start because their port is taken, marking
    /// their tunnels `.conflict`; the rest go ahead ("start the rest, warn").
    ///
    /// Checked in order: tunnels already up, then earlier-activated projects
    /// (and earlier tunnels within a project), then other programs' listening
    /// sockets, then a test bind for ports held by processes we can't inspect.
    private func withoutCollisions(_ candidates: [ForwardKey: [Tunnel]], config: BurrowConfig) async -> [ForwardKey: [Tunnel]] {
        guard !candidates.isEmpty else { return [:] }

        var location: [EntityID: (project: Project, index: Int)] = [:]
        for project in config.projects {
            for (index, tunnel) in project.tunnels.enumerated() { location[tunnel.id] = (project, index) }
        }
        /// Earlier-activated project first, then position within the project.
        func rank(_ tunnel: Tunnel) -> Int {
            guard let place = location[tunnel.id],
                  let order = activationOrder.firstIndex(of: place.project.id) else { return .max }
            return order * 100_000 + place.index
        }
        func label(_ tunnel: Tunnel) -> String {
            guard let project = location[tunnel.id]?.project else { return tunnel.name }
            return "\(tunnel.name) in \(project.name)"
        }

        // Ports held by forwards that are already up.
        var claimed: [(endpoint: Endpoint, tunnel: Tunnel)] = forwards.compactMap { key, users in
            guard let id = users.min(), let tunnel = location[id].map({ $0.project.tunnels[$0.index] }) else { return nil }
            return (CollisionEngine.endpoint(of: Tunnel(id: tunnel.id, name: tunnel.name, machineID: key.machineID, kind: key.kind)), tunnel)
        }

        let ordered = candidates.sorted { lhs, rhs in
            let l = lhs.value.map(rank).min()!, r = rhs.value.map(rank).min()!
            return l != r ? l < r : lhs.value[0].id < rhs.value[0].id
        }
        let needsScan = ordered.contains { CollisionEngine.endpoint(of: $0.value[0]).side == .local }
        let listeners = needsScan ? await Task.detached { PortScanner.listeners() }.value : []
        let ourPIDs = Set(masters.values.compactMap(\.pid))

        var clear: [ForwardKey: [Tunnel]] = [:]
        for (key, tunnels) in ordered {
            let endpoint = CollisionEngine.endpoint(of: tunnels[0])
            var reason: String?
            if let other = claimed.first(where: { CollisionEngine.overlaps($0.endpoint, endpoint) }) {
                reason = "\(endpoint) is already used by \(label(other.tunnel))"
            } else if endpoint.side == .local {
                if let owner = PortScanner.owners(of: endpoint, in: listeners, excluding: ourPIDs).first {
                    reason = "\(endpoint) is in use by \(owner)"
                } else if !PortScanner.canBind(endpoint) {
                    reason = "\(endpoint) is in use by another process"
                }
            }
            if let reason {
                for tunnel in tunnels { tunnelStates[tunnel.id] = .conflict(reason) }
                logs.add(.warning, "Skipped \(tunnels.map(\.name).joined(separator: ", ")): \(reason)", machine: key.machineID)
            } else {
                claimed.append((endpoint, tunnels[0]))
                clear[key] = tunnels
            }
        }
        return clear
    }

    /// Classifies a failed forward: a taken port is a conflict (naming the
    /// owner when it's a local process); anything else is a failure.
    private func forwardProblem(_ error: SSHError, kind: Tunnel.Kind, machine: Machine) async -> TunnelState {
        let message = error.description
        switch kind {
        case .local, .dynamic:
            guard message.contains("already in use") else { return .failed(message) }
            // Taken between our check and ssh's bind; find out by whom.
            let endpoint = CollisionEngine.endpoint(of: Tunnel(name: "", machineID: machine.id, kind: kind))
            let listeners = await Task.detached { PortScanner.listeners() }.value
            let ourPIDs = Set(masters.values.compactMap(\.pid))
            if let owner = PortScanner.owners(of: endpoint, in: listeners, excluding: ourPIDs).first {
                return .conflict("\(endpoint) is in use by \(owner)")
            }
            return .conflict(message)
        case .remote(_, let port, _):
            if message.contains("prohibited") { return .failed(message) }
            return .conflict("Port \(port) on \(machine.name) is already in use, or remote forwarding isn't allowed there")
        }
    }

    private func stopMaster(_ machineID: EntityID, reason: String?) async {
        guard let master = masters.removeValue(forKey: machineID) else { return }
        if let reason { logs.add(.info, "Reconnecting (\(reason))", machine: machineID) }
        await master.stop()
        for key in forwards.keys where key.machineID == machineID {
            forwards[key] = nil
        }
        machineStates[machineID] = nil
    }

    private func masterDied(_ master: ControlMaster, reason: String) {
        let machineID = master.machine.id
        guard masters[machineID] === master else { return }
        masters[machineID] = nil
        machineStates[machineID] = .failed(reason)
        for (key, users) in forwards where key.machineID == machineID {
            forwards[key] = nil
            for tunnelID in users { tunnelStates[tunnelID] = .failed("Connection lost: \(reason)") }
        }
        // Automatic reconnect arrives in milestone 7; toggling the project retries.
    }

    private func describe(_ kind: Tunnel.Kind) -> String {
        SSHCommandBuilder.forwardArguments(kind).joined(separator: " ")
    }

    /// Exits masters left behind by a crashed run, so their ports are freed.
    static func cleanUpStaleMasters(in directory: ControlDirectory, sshPath: String) async {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        // Control sockets are named by 16 hex digits; skip anything else (e.g. the askpass socket).
        for name in names where name.count == 16 && name.allSatisfy(\.isHexDigit) {
            await ControlMaster.exitStaleMaster(at: "\(directory.path)/\(name)", sshPath: sshPath)
        }
    }
}
