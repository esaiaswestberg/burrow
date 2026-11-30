import BurrowCore
import Foundation
import Observation

/// A machine being edited. Exposes flat, bindable fields over the model's
/// enums and optionals; nothing is written until the window saves.
@MainActor @Observable
final class MachineDraft {
    var machine: Machine
    private(set) var original: Machine
    private(set) var isNew: Bool

    /// Remembered so switching to an alias and back doesn't lose them.
    private var manualBackup = Machine.ManualHost(hostname: "")
    private var aliasBackup = ""

    /// Extra ssh options as ordered rows (the model stores a dictionary).
    var optionRows: [OptionRow] {
        didSet { syncOptions() }
    }

    var test: TestState = .idle
    var resolved: SSHConfigReader.Resolved?

    struct OptionRow: Identifiable, Hashable {
        let id = UUID()
        var key: String
        var value: String
    }

    enum TestState: Equatable {
        case idle
        case running
        case finished(ConnectionTest.Outcome)
    }

    init(_ machine: Machine, isNew: Bool) {
        self.machine = machine
        self.original = machine
        self.isNew = isNew
        self.optionRows = machine.options.keys.sorted().map { OptionRow(key: $0, value: machine.options[$0]!) }
        switch machine.source {
        case .manual(let host): manualBackup = host
        case .sshConfigAlias(let alias): aliasBackup = alias
        }
    }

    var isDirty: Bool { isNew || machine != original }

    func didSave() {
        original = machine
        isNew = false
    }

    // MARK: Source

    var usesAlias: Bool {
        get { if case .sshConfigAlias = machine.source { true } else { false } }
        set {
            guard newValue != usesAlias else { return }
            if newValue {
                if case .manual(let host) = machine.source { manualBackup = host }
                machine.source = .sshConfigAlias(aliasBackup)
            } else {
                if case .sshConfigAlias(let alias) = machine.source { aliasBackup = alias }
                machine.source = .manual(manualBackup)
            }
        }
    }

    var alias: String {
        get { if case .sshConfigAlias(let alias) = machine.source { alias } else { "" } }
        set { machine.source = .sshConfigAlias(newValue) }
    }

    private var manual: Machine.ManualHost {
        get { if case .manual(let host) = machine.source { host } else { manualBackup } }
        set { machine.source = .manual(newValue) }
    }

    var hostname: String {
        get { manual.hostname }
        set { manual.hostname = newValue }
    }

    var user: String {
        get { manual.user ?? "" }
        set { manual.user = newValue.isEmpty ? nil : newValue }
    }

    var port: Int {
        get { manual.port }
        set { manual.port = newValue }
    }

    var identityFile: String {
        get { manual.identityFile ?? "" }
        set { manual.identityFile = newValue.isEmpty ? nil : newValue }
    }

    var proxyJump: String {
        get { manual.proxyJump ?? "" }
        set { manual.proxyJump = newValue.isEmpty ? nil : newValue }
    }

    // MARK: Keepalive

    var customKeepalive: Bool {
        get { machine.keepalive != nil }
        set { machine.keepalive = newValue ? (machine.keepalive ?? .default) : nil }
    }

    var keepaliveInterval: Int {
        get { (machine.keepalive ?? .default).interval }
        set { machine.keepalive = .init(interval: newValue, countMax: keepaliveCount) }
    }

    var keepaliveCount: Int {
        get { (machine.keepalive ?? .default).countMax }
        set { machine.keepalive = .init(interval: keepaliveInterval, countMax: newValue) }
    }

    // MARK: Options

    func addOption() {
        optionRows.append(OptionRow(key: "", value: ""))
    }

    func removeOption(_ id: UUID) {
        optionRows.removeAll { $0.id == id }
    }

    private func syncOptions() {
        var options: [String: String] = [:]
        for row in optionRows {
            let key = row.key.trimmingCharacters(in: .whitespaces)
            if !key.isEmpty { options[key] = row.value }
        }
        machine.options = options
    }
}

/// A project being edited. Targets are edited as text so half-typed values
/// ("db:") don't get rejected while typing; they're parsed on save.
@MainActor @Observable
final class ProjectDraft {
    var project: Project
    private(set) var original: Project
    private(set) var isNew: Bool
    /// `host:port` text per local/remote tunnel.
    var targetTexts: [EntityID: String] = [:]
    /// HTTPS settings set aside while a tunnel isn't local (only local
    /// tunnels can have them), restored if it's switched back before saving.
    private var setAsideHTTPS: [EntityID: HTTPSRoute] = [:]

    init(_ project: Project, isNew: Bool) {
        self.project = project
        self.original = project
        self.isNew = isNew
        for tunnel in project.tunnels {
            if let target = tunnel.target { targetTexts[tunnel.id] = target.description }
        }
    }

    var isDirty: Bool {
        isNew || project != original || project.tunnels.contains { tunnel in
            guard let text = targetTexts[tunnel.id], let target = tunnel.target else { return false }
            return text != target.description
        }
    }

    func didSave() {
        original = project
        isNew = false
    }

    /// Parses every target text into its tunnel. Returns a message if one is invalid.
    func commitTexts() -> String? {
        for index in project.tunnels.indices {
            let tunnel = project.tunnels[index]
            guard tunnel.target != nil, let text = targetTexts[tunnel.id] else { continue }
            do {
                project.tunnels[index].target = try HostPort(parsing: text)
            } catch {
                return "\(tunnel.name.isEmpty ? "A tunnel" : tunnel.name): \(error.description)"
            }
        }
        return nil
    }

    /// The tunnel as it would be saved, with its target text applied when valid.
    func effective(_ tunnel: Tunnel) -> Tunnel {
        var copy = tunnel
        if copy.target != nil, let text = targetTexts[tunnel.id], let parsed = try? HostPort(parsing: text) {
            copy.target = parsed
        }
        return copy
    }

    var effectiveProject: Project {
        var copy = project
        copy.tunnels = project.tunnels.map(effective)
        return copy
    }

    func targetIsValid(_ tunnel: Tunnel) -> Bool {
        guard tunnel.target != nil, let text = targetTexts[tunnel.id] else { return true }
        return (try? HostPort(parsing: text)) != nil
    }

    // MARK: Tunnels

    func addTunnel(machineID: EntityID?, in config: BurrowConfig) {
        var withDraft = config
        withDraft.upsert(project)
        let id = withDraft.unusedID(preferring: "\(project.id.rawValue)-tunnel")
        let tunnel = Tunnel(id: id, name: "Tunnel \(project.tunnels.count + 1)", machineID: machineID ?? "",
                            kind: .local(bind: nil, port: 8080, target: .init(host: "localhost", port: 8080)))
        project.tunnels.append(tunnel)
        targetTexts[id] = "localhost:8080"
    }

    func removeTunnel(_ id: EntityID) {
        project.tunnels.removeAll { $0.id == id }
        targetTexts[id] = nil
    }

    func moveTunnel(_ id: EntityID, by offset: Int) {
        guard let index = project.tunnels.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard project.tunnels.indices.contains(target) else { return }
        project.tunnels.swapAt(index, target)
    }

    // MARK: HTTPS

    /// Turns HTTPS on or off for a local tunnel. Off keeps the settings aside,
    /// so turning it back on before saving restores them; first time on, the
    /// domain is suggested from the project and tunnel names.
    func setHTTPS(_ on: Bool, for id: EntityID, in config: BurrowConfig) {
        guard let index = project.tunnels.firstIndex(where: { $0.id == id }) else { return }
        if on {
            guard project.tunnels[index].https == nil else { return }
            project.tunnels[index].https = setAsideHTTPS.removeValue(forKey: id)
                ?? HTTPSRoute(domain: suggestedDomain(for: project.tunnels[index].name, in: config))
        } else if let https = project.tunnels[index].https {
            setAsideHTTPS[id] = https
            project.tunnels[index].https = nil
        }
    }

    /// `<project>.test`, or `<name>.<project>.test` once that's taken.
    func suggestedDomain(for name: String, in config: BurrowConfig) -> String {
        func slug(_ text: String) -> String {
            let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
            let mapped = folded.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
            return String(mapped).split(separator: "-").joined(separator: "-")
        }
        var withDraft = config
        withDraft.upsert(project)
        let used = Set(withDraft.projects.flatMap { project in
            project.tunnels.compactMap { $0.https?.normalizedDomain } + project.sites.map(\.route.normalizedDomain)
        })
        let base = (slug(project.name).isEmpty ? "app" : slug(project.name)) + ".test"
        if !used.contains(base) { return base }
        let named = (slug(name).isEmpty ? "site" : slug(name)) + "." + base
        var candidate = named
        var counter = 2
        while used.contains(candidate) {
            candidate = "\(counter)-\(named)"
            counter += 1
        }
        return candidate
    }

    // MARK: Local sites

    func addSite(in config: BurrowConfig) {
        var withDraft = config
        withDraft.upsert(project)
        let id = withDraft.unusedID(preferring: "\(project.id.rawValue)-site")
        project.sites.append(LocalSite(id: id, name: "Site \(project.sites.count + 1)", port: 3000,
                                       route: HTTPSRoute(domain: suggestedDomain(for: "site \(project.sites.count + 1)", in: config))))
    }

    func removeSite(_ id: EntityID) {
        project.sites.removeAll { $0.id == id }
    }

    /// Switches a tunnel's type, keeping its port and bind and a sensible target.
    func setKind(_ kind: Tunnel.KindName, of id: EntityID) {
        guard let index = project.tunnels.firstIndex(where: { $0.id == id }) else { return }
        let tunnel = project.tunnels[index]
        let bind = tunnel.kind.bindAddress
        let port = tunnel.kind.listenPort
        let target = tunnel.target ?? HostPort(host: "localhost", port: port)
        switch kind {
        case .local: project.tunnels[index].kind = .local(bind: bind, port: port, target: target)
        case .remote: project.tunnels[index].kind = .remote(bind: bind, port: port, target: target)
        case .dynamic: project.tunnels[index].kind = .dynamic(bind: bind, port: port)
        }
        if kind == .local {
            if project.tunnels[index].https == nil { project.tunnels[index].https = setAsideHTTPS.removeValue(forKey: id) }
        } else if let https = project.tunnels[index].https {
            setAsideHTTPS[id] = https
            project.tunnels[index].https = nil
        }
        if kind != .dynamic, targetTexts[id] == nil { targetTexts[id] = target.description }
    }
}

extension Tunnel {
    /// The three tunnel types, for pickers.
    enum KindName: String, CaseIterable, Identifiable {
        case local, remote, dynamic
        var id: Self { self }
        var label: String {
            switch self {
            case .local: "Local (-L)"
            case .remote: "Remote (-R)"
            case .dynamic: "SOCKS (-D)"
            }
        }
    }

    var kindName: KindName {
        switch kind {
        case .local: .local
        case .remote: .remote
        case .dynamic: .dynamic
        }
    }

    var target: HostPort? {
        get {
            switch kind {
            case .local(_, _, let target), .remote(_, _, let target): target
            case .dynamic: nil
            }
        }
        set {
            guard let newValue else { return }
            switch kind {
            case let .local(bind, port, _): kind = .local(bind: bind, port: port, target: newValue)
            case let .remote(bind, port, _): kind = .remote(bind: bind, port: port, target: newValue)
            case .dynamic: break
            }
        }
    }

    var port: Int {
        get { kind.listenPort }
        set {
            switch kind {
            case let .local(bind, _, target): kind = .local(bind: bind, port: newValue, target: target)
            case let .remote(bind, _, target): kind = .remote(bind: bind, port: newValue, target: target)
            case let .dynamic(bind, _): kind = .dynamic(bind: bind, port: newValue)
            }
        }
    }

    /// Bind address as text; empty means the default.
    var bindText: String {
        get { kind.bindAddress ?? "" }
        set {
            let bind = newValue.trimmingCharacters(in: .whitespaces).isEmpty ? nil : newValue
            switch kind {
            case let .local(_, port, target): kind = .local(bind: bind, port: port, target: target)
            case let .remote(_, port, target): kind = .remote(bind: bind, port: port, target: target)
            case let .dynamic(_, port): kind = .dynamic(bind: bind, port: port)
            }
        }
    }
}

extension HTTPSRoute {
    /// The path as text; empty means the whole domain.
    var pathText: String {
        get { path ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespaces)
            path = trimmed.isEmpty ? nil : trimmed
        }
    }

    /// `https://domain[:port]/path` for opening in a browser; nil for wildcards.
    func url(httpsPort: Int) -> URL? {
        guard !DomainName.isWildcard(domain), DomainName.problem(domain) == nil else { return nil }
        let port = httpsPort == 443 ? "" : ":\(httpsPort)"
        return URL(string: "https://\(normalizedDomain)\(port)\(normalizedPath == "/" ? "/" : normalizedPath + "/")")
    }
}
