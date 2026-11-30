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
    case failed(String)
}

/// Summary of a project for the menu.
public enum ProjectStatus: Hashable, Sendable {
    case inactive
    case starting
    /// All enabled tunnels are up.
    case up
    /// Active, but some tunnels failed.
    case degraded(failed: Int, of: Int)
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
    @ObservationIgnored private var masters: [EntityID: ControlMaster] = [:]
    /// Forwards currently set up on a master, with the tunnels relying on each.
    @ObservationIgnored private var forwards: [ForwardKey: Set<EntityID>] = [:]
    @ObservationIgnored private var reconcileTask: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherPass = false
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?

    /// One forward on one machine's connection.
    private struct ForwardKey: Hashable {
        var machineID: EntityID
        var kind: Tunnel.Kind
    }

    public init(
        logs: LogStore = LogStore(),
        directory: ControlDirectory = .default,
        config: @escaping @MainActor () -> BurrowConfig
    ) {
        self.logs = logs
        self.directory = directory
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
            activeProjectIDs.insert(projectID)
        } else {
            activeProjectIDs.remove(projectID)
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
        if failed > 0 { return .degraded(failed: failed, of: states.count) }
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
        let missing = desired.filter { forwards[$0.key] == nil }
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
            let fresh = ControlMaster(machine: machine, sshPath: sshPath, directory: directory, logs: logs)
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
                for tunnel in tunnels { tunnelStates[tunnel.id] = .failed(error.description) }
                logs.add(.error, "\(names) failed: \(error.description)", machine: machineID)
            }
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
        for name in names {
            await ControlMaster.exitStaleMaster(at: "\(directory.path)/\(name)", sshPath: sshPath)
        }
    }
}
