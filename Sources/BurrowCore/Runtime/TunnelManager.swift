import Foundation
import Observation

/// Connection state of a machine. Absent from ``TunnelManager/machineStates`` means idle.
public enum MachineState: Hashable, Sendable {
    case connecting
    case connected
    /// Lost or couldn't connect; Burrow will try again on its own.
    case reconnecting(attempt: Int, reason: String)
    /// Offline; reconnects once the network is back.
    case waitingForNetwork
    /// Won't be retried automatically (e.g. login cancelled, wrong password,
    /// or reconnecting is turned off). Toggling a project retries.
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
    /// How often Burrow checks on things. Tests shorten these.
    public struct Timing: Sendable {
        /// Periodic check that forwards are still listening, and retry of
        /// tunnels skipped for port conflicts.
        public var healthInterval: Duration = .seconds(30)
        /// How long a connection gets to answer after wake or a network change.
        public var probeTimeout: Duration = .seconds(5)
        /// Randomize reconnect delays slightly.
        public var jitter = true
        /// How long a login may take, including time spent typing at prompts.
        public var connectTimeout: Duration = .seconds(180)

        public init(healthInterval: Duration = .seconds(30), probeTimeout: Duration = .seconds(5), jitter: Bool = true,
                    connectTimeout: Duration = .seconds(180)) {
            self.healthInterval = healthInterval
            self.probeTimeout = probeTimeout
            self.jitter = jitter
            self.connectTimeout = connectTimeout
        }
    }

    public private(set) var activeProjectIDs: Set<EntityID> = []
    /// Active projects in the order they were turned on; the first one wins
    /// a clash (ports, HTTPS domains). Changes together with ``activeProjectIDs``.
    public var activeProjectOrder: [EntityID] { activationOrder }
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
    @ObservationIgnored private let timing: Timing
    /// Machines waiting to reconnect, or blocked after a permanent failure.
    @ObservationIgnored private var retries: [EntityID: Retry] = [:]
    @ObservationIgnored private var retryTimer: Task<Void, Never>?
    @ObservationIgnored private var healthTask: Task<Void, Never>?
    /// Forwards ssh refused for a reason other than a busy port; retried only
    /// when the user acts (toggle, config edit) or the machine reconnects.
    @ObservationIgnored private var forwardFailures: [ForwardKey: String] = [:]
    @ObservationIgnored private var networkAvailable = true
    @ObservationIgnored private var pendingLivenessCheck = false
    @ObservationIgnored private var pendingHealthCheck = false

    /// Called with the active projects (earliest first) whenever the user
    /// changes them, so the app can restore them on the next launch.
    @ObservationIgnored public var onActiveProjectsChanged: (([EntityID]) -> Void)?
    /// Things worth telling the user about; the app shows them as notifications.
    @ObservationIgnored public var onEvent: ((TunnelEvent) -> Void)?
    /// Projects whose onUp hook ran during the current activation.
    @ObservationIgnored private var hooksFired: Set<EntityID> = []
    /// Projects turned off whose onDown hook runs once their tunnels are closed.
    @ObservationIgnored private var pendingDownHooks: [Project] = []
    /// Conflicts already reported, so a retry every 30 s doesn't repeat them.
    @ObservationIgnored private var reportedConflicts: [EntityID: String] = [:]

    private struct Retry {
        /// The machine as configured when it failed; editing it clears the retry.
        var machine: Machine
        /// Failed attempts so far, as shown to the user.
        var attempts = 0
        var reason = ""
        /// What tunnels show while blocked ("Connection lost: …" or "Couldn't connect: …").
        var tunnelMessage = ""
        /// A dropped connection is retried at once; a failed connect waits a
        /// second first, since retrying a refusal immediately rarely helps.
        var startedWithLoss = false
        /// nil: permanent, wait for the user. Otherwise the earliest next try.
        var notBefore: ContinuousClock.Instant?
    }

    /// One forward on one machine's connection.
    private struct ForwardKey: Hashable {
        var machineID: EntityID
        var kind: Tunnel.Kind
    }

    public init(
        logs: LogStore = LogStore(),
        directory: ControlDirectory = .default,
        auth: AuthCoordinator? = nil,
        timing: Timing = Timing(),
        config: @escaping @MainActor () -> BurrowConfig
    ) {
        self.logs = logs
        self.directory = directory
        self.auth = auth
        self.timing = timing
        self.configProvider = config
        let sshPath = config().preferences.sshPath
        cleanupTask = Task { await Self.cleanUpStaleMasters(in: directory, sshPath: sshPath) }
        // Holds self weakly, so it ends once the manager is gone.
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.healthInterval)
                guard let self else { return }
                self.healthTick()
            }
        }
    }


    // MARK: Intent

    public func isActive(_ projectID: EntityID) -> Bool {
        activeProjectIDs.contains(projectID)
    }

    public func setActive(_ projectID: EntityID, _ active: Bool) {
        if active {
            if activeProjectIDs.insert(projectID).inserted { activationOrder.append(projectID) }
            // Turning a project on is the user asking to try now.
            let machines = Set(configProvider().project(projectID)?.tunnels.map(\.machineID) ?? [])
            for machineID in machines { retries[machineID] = nil }
            forwardFailures = forwardFailures.filter { !machines.contains($0.key.machineID) }
        } else {
            if activeProjectIDs.remove(projectID) != nil, hooksFired.remove(projectID) != nil,
               let project = configProvider().project(projectID) {
                pendingDownHooks.append(project)
            }
            activationOrder.removeAll { $0 == projectID }
        }
        onActiveProjectsChanged?(activationOrder)
        requestReconcile()
    }

    /// Re-activates projects from the last run, in their original order.
    /// Ids no longer in the config are ignored.
    public func restore(_ projectIDs: [EntityID]) {
        let config = configProvider()
        for id in projectIDs where config.project(id) != nil && activeProjectIDs.insert(id).inserted {
            activationOrder.append(id)
        }
        if !activeProjectIDs.isEmpty {
            logs.add(.info, "Restoring \(activeProjectIDs.count) active project(s) from the last run")
            requestReconcile()
        }
    }

    /// Call after the Mac wakes: connections that look alive may be dead,
    /// so check each one and reconnect right away instead of waiting out
    /// backoff or ServerAlive timeouts.
    public func systemDidWake() {
        guard !machineStates.isEmpty else { return }
        logs.add(.info, "Woke from sleep; checking connections")
        pendingLivenessCheck = true
        retryWaitingMachinesNow()
        requestReconcile()
    }

    /// Call when connectivity changes (from ``NetworkMonitor``).
    public func networkDidChange(available: Bool) {
        let wasAvailable = networkAvailable
        networkAvailable = available
        if available {
            guard !machineStates.isEmpty else { return }
            logs.add(.info, wasAvailable ? "Network changed; checking connections" : "Network is back; reconnecting")
            pendingLivenessCheck = true
            retryWaitingMachinesNow()
            requestReconcile()
        } else {
            logs.add(.warning, "Network is offline")
            for (machineID, state) in machineStates {
                if case .reconnecting = state { machineStates[machineID] = .waitingForNetwork }
            }
        }
    }

    public func toggle(_ projectID: EntityID) {
        setActive(projectID, !isActive(projectID))
    }

    /// Call when the config changed, so edits to active projects take effect.
    public func configDidChange() {
        forwardFailures.removeAll()
        requestReconcile()
    }

    /// Burrow's own ssh processes, whose listening sockets aren't conflicts.
    public var masterPIDs: Set<Int32> {
        Set(masters.values.compactMap(\.pid))
    }

    /// When the machine reconnects on its own next, or nil.
    public func nextAttempt(for machineID: EntityID) -> ContinuousClock.Instant? {
        retries[machineID]?.notBefore
    }

    /// Deactivates everything and closes every connection.
    ///
    /// Doesn't report the change to ``onActiveProjectsChanged``: quitting
    /// shouldn't forget what to restore next time.
    public func shutdown() async {
        activeProjectIDs.removeAll()
        activationOrder.removeAll()
        // Quitting doesn't run onDown hooks: the app is going away and can't wait for them.
        hooksFired.removeAll()
        retries.removeAll()
        retryTimer?.cancel()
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
                runHooks()
            } while needsAnotherPass
            reconcileTask = nil
        }
    }

    private func reconcile() async {
        let config = configProvider()
        // Projects deleted from the config can't stay active.
        let before = activationOrder
        activeProjectIDs = activeProjectIDs.filter { config.project($0) != nil }
        activationOrder = activationOrder.filter(activeProjectIDs.contains)
        if activationOrder != before { onActiveProjectsChanged?(activationOrder) }

        if pendingLivenessCheck {
            pendingLivenessCheck = false
            await dropUnresponsiveMasters()
        }
        if pendingHealthCheck {
            pendingHealthCheck = false
            await dropVanishedForwards()
        }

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

        // Close connections nothing needs any more, and forget their retries.
        let neededMachines = Set(desired.keys.map(\.machineID))
        for machineID in masters.keys where !neededMachines.contains(machineID) {
            await stopMaster(machineID, reason: nil)
        }
        for machineID in machineStates.keys where !neededMachines.contains(machineID) {
            machineStates[machineID] = nil
        }
        retries = retries.filter { neededMachines.contains($0.key) && config.machine($0.key) == $0.value.machine }
        forwardFailures = forwardFailures.filter { desired[$0.key] != nil }

        // Forwards ssh refused stay failed until the user acts.
        for (key, reason) in forwardFailures {
            for tunnel in desired[key, default: []] { tunnelStates[tunnel.id] = .failed(reason) }
        }

        // Connect and add missing forwards. Machines are brought up in
        // parallel so a slow or unreachable host doesn't hold up the others.
        let missing = await withoutCollisions(
            desired.filter { forwards[$0.key] == nil && forwardFailures[$0.key] == nil }, config: config)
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
        let tunnelIDs = pending.flatMap { $0.value.map(\.id) }
        if let existing = masters[machineID], existing.isRunning {
            master = existing
        } else {
            if let retry = retries[machineID] {
                guard let notBefore = retry.notBefore else {
                    // Permanent failure: wait for the user.
                    for id in tunnelIDs { tunnelStates[id] = .failed(retry.tunnelMessage) }
                    return
                }
                if notBefore > .now {
                    for id in tunnelIDs { tunnelStates[id] = .starting }
                    return
                }
            }
            for id in tunnelIDs { tunnelStates[id] = .starting }
            guard networkAvailable else {
                machineStates[machineID] = .waitingForNetwork
                return
            }
            if case .reconnecting = machineStates[machineID] {} else {
                machineStates[machineID] = .connecting
            }
            let fresh = ControlMaster(machine: machine, sshPath: sshPath, directory: directory, logs: logs, auth: auth)
            fresh.onUnexpectedExit = { [weak self, weak fresh] reason in
                guard let self, let fresh else { return }
                self.masterDied(fresh, reason: reason)
            }
            masters[machineID] = fresh
            do {
                try await fresh.start(directory: directory, timeout: timing.connectTimeout)
            } catch {
                masters[machineID] = nil
                connectionProblem(machine, reason: error.description, tunnels: tunnelIDs, lost: false)
                return
            }
            master = fresh
            if let retry = retries.removeValue(forKey: machineID), retry.attempts > 0 {
                logs.add(.info, "Reconnected after \(retry.attempts) attempt(s)", machine: machineID)
                if retry.startedWithLoss {
                    onEvent?(.reconnected(machine: machineID, name: machine.name))
                }
            }
            machineStates[machineID] = .connected
            // A fresh connection may succeed where the old one refused.
            forwardFailures = forwardFailures.filter { $0.key.machineID != machineID }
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
                if case .failed(let reason) = problem { forwardFailures[key] = reason }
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
        var newlySkipped: [EntityID: (String, [String])] = [:]
        defer {
            for (id, skipped) in newlySkipped.sorted(by: { $0.key < $1.key }) {
                onEvent?(.tunnelsSkipped(project: id, name: skipped.0, reasons: skipped.1))
            }
        }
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
                let fresh = tunnels.filter { reportedConflicts[$0.id] != reason }
                if !fresh.isEmpty {
                    logs.add(.warning, "Skipped \(fresh.map(\.name).joined(separator: ", ")): \(reason)", machine: key.machineID)
                    for tunnel in fresh {
                        reportedConflicts[tunnel.id] = reason
                        if let project = location[tunnel.id]?.project {
                            newlySkipped[project.id, default: (project.name, [])].1.append("\(tunnel.name): \(reason)")
                        }
                    }
                }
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
        var users: [EntityID] = []
        for (key, ids) in forwards where key.machineID == machineID {
            forwards[key] = nil
            users += ids
        }
        connectionProblem(master.machine, reason: reason, tunnels: users, lost: true)
        requestReconcile()
    }

    // MARK: Hooks

    /// After each pass: run onUp for projects that just became fully up
    /// (once per activation, not after every reconnect), and onDown for
    /// projects turned off since.
    private func runHooks() {
        let config = configProvider()
        for (tunnelID, _) in reportedConflicts {
            if case .conflict = tunnelStates[tunnelID] {} else { reportedConflicts[tunnelID] = nil }
        }
        for project in config.projects where isActive(project.id) && !hooksFired.contains(project.id) {
            guard status(of: project) == .up, !project.tunnels.filter(\.enabled).isEmpty else { continue }
            hooksFired.insert(project.id)
            if let command = project.hooks.onUp { launchHook(command, .up, project) }
        }
        let down = pendingDownHooks
        pendingDownHooks.removeAll()
        for project in down {
            if let command = project.hooks.onDown { launchHook(command, .down, project) }
        }
    }

    private func launchHook(_ command: String, _ event: HookRunner.Event, _ project: Project) {
        logs.add(.info, "Running \(event == .up ? "onUp" : "onDown") hook for \(project.name): \(command)")
        Task {
            let result = await HookRunner.run(command, event: event, project: project)
            guard let result else {
                logs.add(.error, "\(project.name) \(event.rawValue) hook timed out after 30 seconds")
                return
            }
            let output = (result.stdout + result.stderr).split(whereSeparator: \.isNewline).prefix(20)
            for line in output { logs.add(.info, "hook: \(line)") }
            if result.status != 0 {
                logs.add(.warning, "\(project.name) \(event.rawValue) hook exited with status \(result.status)")
            }
        }
    }

    // MARK: Reconnecting

    /// Records a failed or lost connection: schedules a reconnect with
    /// backoff when that can help, otherwise marks the machine failed.
    private func connectionProblem(_ machine: Machine, reason: String, tunnels: [EntityID], lost: Bool) {
        let machineID = machine.id
        let settings = configProvider().preferences.reconnect
        if lost, retries[machineID] == nil {
            onEvent?(.connectionLost(machine: machineID, name: machine.name, reason: reason))
        }
        let message = "\(lost ? "Connection lost" : "Couldn't connect"): \(reason)"
        let sentence = message.hasSuffix(".") ? String(message.dropLast()) : message
        guard settings.enabled, ReconnectPolicy.isRetryable(reason) else {
            retries[machineID] = Retry(machine: machine, reason: reason, tunnelMessage: message, notBefore: nil)
            machineStates[machineID] = .failed(reason)
            if ["Authentication failed", "Permission denied", "was wrong"].contains(where: reason.contains) {
                onEvent?(.loginFailed(machine: machineID, name: machine.name, reason: reason))
            }
            for id in tunnels { tunnelStates[id] = .failed(message) }
            if !settings.enabled, ReconnectPolicy.isRetryable(reason) {
                logs.add(.info, "Not reconnecting: turned off in preferences", machine: machineID)
            }
            return
        }

        var retry = retries[machineID] ?? Retry(machine: machine, startedWithLoss: lost)
        retry.machine = machine
        retry.attempts += 1
        retry.reason = reason
        retry.tunnelMessage = message
        let step = retry.attempts + (retry.startedWithLoss ? 0 : 1)
        let delay = ReconnectPolicy.delay(forAttempt: step, maxSeconds: settings.maxBackoffSeconds,
                                          jitter: timing.jitter)
        retry.notBefore = .now + delay
        retries[machineID] = retry
        machineStates[machineID] = networkAvailable
            ? .reconnecting(attempt: retry.attempts, reason: reason)
            : .waitingForNetwork
        for id in tunnels { tunnelStates[id] = .starting }
        let when = delay == .zero ? "now" : "in \(delay.formatted(.units(allowed: [.seconds], width: .narrow)))"
        logs.add(.warning, "\(sentence). Retrying \(when) (attempt \(retry.attempts))", machine: machineID)
        scheduleRetry()
    }

    /// Wakes up for the earliest pending reconnect.
    private func scheduleRetry() {
        retryTimer?.cancel()
        guard let next = retries.values.compactMap(\.notBefore).min() else { return }
        retryTimer = Task { [weak self] in
            try? await Task.sleep(until: next, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.requestReconcile()
        }
    }

    /// Skips the remaining backoff for machines waiting to reconnect (wake,
    /// network back). Permanent failures still wait for the user.
    private func retryWaitingMachinesNow() {
        for (machineID, retry) in retries where retry.notBefore != nil {
            retries[machineID]?.notBefore = .now
            retries[machineID]?.attempts = 0
            retries[machineID]?.startedWithLoss = true
        }
    }

    /// Restarts connections that no longer answer (after sleep or a network change).
    private func dropUnresponsiveMasters() async {
        let running = masters.filter { $0.value.isRunning }
        let checks = running.map { machineID, master in
            Task { (machineID, master, await master.isResponsive(timeout: timing.probeTimeout)) }
        }
        for check in checks {
            let (machineID, master, alive) = await check.value
            guard !alive, masters[machineID] === master else { continue }
            logs.add(.warning, "Connection stopped responding; reconnecting", machine: machineID)
            masters[machineID] = nil
            await master.stop()
            var users: [EntityID] = []
            for (key, ids) in forwards where key.machineID == machineID {
                forwards[key] = nil
                users += ids
            }
            connectionProblem(master.machine, reason: "Connection stopped responding", tunnels: users, lost: true)
        }
    }

    // MARK: Health

    private func healthTick() {
        guard !activeProjectIDs.isEmpty else { return }
        pendingHealthCheck = true
        // The pass also retries tunnels skipped for port conflicts.
        requestReconcile()
    }

    /// Re-adds local forwards whose listening socket disappeared although
    /// their master is still running. Checked by looking at the master's
    /// sockets, never by connecting through the tunnel (which would open
    /// a real connection to the target every time).
    private func dropVanishedForwards() async {
        let local = forwards.keys.filter {
            CollisionEngine.endpoint(of: Tunnel(name: "", machineID: $0.machineID, kind: $0.kind)).side == .local
        }
        guard !local.isEmpty else { return }
        let listeners = await Task.detached { PortScanner.listeners() }.value
        for key in local {
            guard let master = masters[key.machineID], let pid = master.pid else { continue }
            let endpoint = CollisionEngine.endpoint(of: Tunnel(name: "", machineID: key.machineID, kind: key.kind))
            let owned = listeners.filter { $0.pid == pid }
            guard PortScanner.owners(of: endpoint, in: owned).isEmpty else { continue }
            logs.add(.warning, "\(describe(key.kind)) stopped listening; re-adding it", machine: key.machineID)
            await master.cancel(key.kind)
            forwards[key] = nil
        }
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
