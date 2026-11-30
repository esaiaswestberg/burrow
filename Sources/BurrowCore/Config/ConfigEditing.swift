/// Edits the GUI makes to a config. Each returns a new value; the store
/// validates and saves it.
extension BurrowConfig {
    /// Replaces the machine with the same id, or appends it.
    public mutating func upsert(_ machine: Machine) {
        if let index = machines.firstIndex(where: { $0.id == machine.id }) {
            machines[index] = machine
        } else {
            machines.append(machine)
        }
    }

    /// Replaces the project with the same id, or appends it.
    public mutating func upsert(_ project: Project) {
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index] = project
        } else {
            projects.append(project)
        }
    }

    public mutating func removeMachine(_ id: EntityID) {
        machines.removeAll { $0.id == id }
    }

    public mutating func removeProject(_ id: EntityID) {
        projects.removeAll { $0.id == id }
    }

    /// Tunnels that go through a machine, e.g. to warn before deleting it.
    public func tunnels(using machineID: EntityID) -> [(project: Project, tunnel: Tunnel)] {
        projects.flatMap { project in
            project.tunnels.filter { $0.machineID == machineID }.map { (project, $0) }
        }
    }

    /// Every id in use: machines, projects, tunnels and sites share one namespace.
    var allIDs: Set<EntityID> {
        Set(machines.map(\.id) + projects.map(\.id)
            + projects.flatMap { $0.tunnels.map(\.id) + $0.sites.map(\.id) })
    }

    /// An id that isn't used by any machine, project, tunnel or site yet, based on
    /// `preferred` (lowercased, spaces and odd characters turned into dashes).
    public func unusedID(preferring preferred: String) -> EntityID {
        let slug = preferred.lowercased()
            .map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." ? $0 : "-" }
            .reduce(into: "") { result, character in
                if character == "-", result.hasSuffix("-") { return }
                result.append(character)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = slug.isEmpty ? "item" : slug
        let taken = allIDs
        var candidate = EntityID(rawValue: base)
        var counter = 2
        while taken.contains(candidate) {
            candidate = EntityID(rawValue: "\(base)-\(counter)")
            counter += 1
        }
        return candidate
    }
}

/// Validation results for one machine or project being edited.
public struct EntityIssues: Sendable {
    /// Issues on the entity itself, keyed by field (`name`, `port`, `options.X`, …).
    public var fields: [String: [ConfigIssue]] = [:]
    /// Issues on a project's tunnels, keyed by tunnel id, then field
    /// (`""` for the tunnel as a whole, `local.port`, …).
    public var tunnels: [EntityID: [String: [ConfigIssue]]] = [:]
    /// Issues on a project's local sites, keyed by site id, then field.
    public var sites: [EntityID: [String: [ConfigIssue]]] = [:]

    public var all: [ConfigIssue] {
        fields.values.flatMap { $0 } + tunnels.values.flatMap { $0.values.flatMap { $0 } }
            + sites.values.flatMap { $0.values.flatMap { $0 } }
    }

    public var hasErrors: Bool { all.contains { $0.severity == .error } }

    /// Validates `config` with `machine` in place and keeps what concerns it.
    public static func of(machine: Machine, in config: BurrowConfig) -> EntityIssues {
        var edited = config
        edited.upsert(machine)
        guard let index = edited.machines.firstIndex(where: { $0.id == machine.id }) else { return .init() }
        var result = EntityIssues()
        for issue in ConfigValidator.validate(edited) {
            guard let field = Self.field(issue.path, prefix: "machines[\(index)]") else { continue }
            result.fields[field, default: []].append(issue)
        }
        return result
    }

    /// Validates `config` with `project` in place and keeps what concerns it.
    public static func of(project: Project, in config: BurrowConfig) -> EntityIssues {
        var edited = config
        edited.upsert(project)
        guard let index = edited.projects.firstIndex(where: { $0.id == project.id }) else { return .init() }
        var result = EntityIssues()
        for issue in ConfigValidator.validate(edited) {
            guard let field = Self.field(issue.path, prefix: "projects[\(index)]") else { continue }
            if let (t, rest) = Self.element(field, list: "tunnels"), project.tunnels.indices.contains(t) {
                result.tunnels[project.tunnels[t].id, default: [:]][rest, default: []].append(issue)
            } else if let (s, rest) = Self.element(field, list: "sites"), project.sites.indices.contains(s) {
                result.sites[project.sites[s].id, default: [:]][rest, default: []].append(issue)
            } else {
                result.fields[field, default: []].append(issue)
            }
        }
        return result
    }

    /// `tunnels[3].local.port` with list `tunnels` → (3, `local.port`).
    static func element(_ field: String, list: String) -> (Int, String)? {
        guard field.hasPrefix(list + "["), let close = field.firstIndex(of: "]"),
              let index = Int(field[field.index(field.startIndex, offsetBy: list.count + 1)..<close])
        else { return nil }
        var rest = String(field[field.index(after: close)...])
        if rest.hasPrefix(".") { rest.removeFirst() }
        return (index, rest)
    }

    /// `machines[2].port` with prefix `machines[2]` → `port`; nil if unrelated.
    static func field(_ path: String, prefix: String) -> String? {
        guard path == prefix || path.hasPrefix(prefix + ".") || path.hasPrefix(prefix + "[") else { return nil }
        var rest = String(path.dropFirst(prefix.count))
        if rest.hasPrefix(".") { rest.removeFirst() }
        return rest
    }
}

import Foundation
