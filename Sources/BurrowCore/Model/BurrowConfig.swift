/// Everything stored in `config.yaml`.
public struct BurrowConfig: Hashable, Sendable {
    /// The schema version this build reads and writes.
    public static let currentVersion = 1

    public var version: Int
    public var preferences: Preferences
    public var machines: [Machine]
    public var projects: [Project]

    public init(version: Int = BurrowConfig.currentVersion, preferences: Preferences = Preferences(),
                machines: [Machine] = [], projects: [Project] = []) {
        self.version = version
        self.preferences = preferences
        self.machines = machines
        self.projects = projects
    }

    public func machine(_ id: EntityID) -> Machine? {
        machines.first { $0.id == id }
    }

    public func project(_ id: EntityID) -> Project? {
        projects.first { $0.id == id }
    }
}

extension BurrowConfig: Codable {
    private enum CodingKeys: String, CodingKey {
        case version, preferences, machines, projects
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? BurrowConfig.currentVersion
        preferences = try c.decodeIfPresent(Preferences.self, forKey: .preferences) ?? Preferences()
        machines = try c.decodeIfPresent([Machine].self, forKey: .machines) ?? []
        projects = try c.decodeIfPresent([Project].self, forKey: .projects) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        // Leave untouched preferences out so the file stays short.
        if preferences != Preferences() { try c.encode(preferences, forKey: .preferences) }
        try c.encode(machines, forKey: .machines)
        try c.encode(projects, forKey: .projects)
    }
}
