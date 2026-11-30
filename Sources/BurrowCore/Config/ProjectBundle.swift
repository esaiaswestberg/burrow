import Yams

/// A project in its own YAML file, with the machines its tunnels use, for
/// sharing with someone else or another Mac. Secrets are never included:
/// they live in Keychain, not in the config.
public struct ProjectBundle: Codable, Sendable {
    public static let kindName = "burrow-project"

    public var kind = ProjectBundle.kindName
    public var version = BurrowConfig.currentVersion
    public var project: Project
    public var machines: [Machine]

    /// What importing did, to tell the user.
    public struct ImportReport: Equatable, Sendable {
        public var projectName: String
        public var addedMachines: [String] = []
        /// Machines that were already set up (same ssh alias or same host, user and port).
        public var reusedMachines: [String] = []
    }

    public enum ImportError: Error, Equatable, CustomStringConvertible {
        case notABundle
        case unsupportedVersion(Int)
        case invalid(String)

        public var description: String {
            switch self {
            case .notABundle: "This isn't a Burrow project file."
            case .unsupportedVersion(let version): "It was made by a newer Burrow (format \(version)). Update Burrow to import it."
            case .invalid(let message): "The file has a problem: \(message)"
            }
        }
    }

    /// The YAML for one project of `config`.
    public static func export(_ projectID: EntityID, from config: BurrowConfig) throws -> String {
        guard let project = config.project(projectID) else { throw ImportError.invalid("no such project") }
        let used = Set(project.tunnels.map(\.machineID))
        let bundle = ProjectBundle(project: project, machines: config.machines.filter { used.contains($0.id) })
        let header = """
            # Burrow project "\(project.name)". Import it with File > Import Project in Burrow.
            # Passwords and passphrases aren't included; Burrow asks for them on first connect.

            """
        return header + (try YAMLEncoder().encode(bundle))
    }

    /// Adds the bundle's project to `config`, reusing machines that already
    /// exist and renaming ids that would clash.
    public static func importing(_ yaml: String, into config: BurrowConfig) throws(ImportError) -> (BurrowConfig, ImportReport) {
        let bundle: ProjectBundle
        do {
            guard let node = try Yams.compose(yaml: yaml), node["kind"]?.string == kindName else {
                throw ImportError.notABundle
            }
            if let version = node["version"]?.int, version > BurrowConfig.currentVersion {
                throw ImportError.unsupportedVersion(version)
            }
            bundle = try YAMLDecoder().decode(ProjectBundle.self, from: node)
        } catch let error as ImportError {
            throw error
        } catch let error as DecodingError {
            throw .invalid(ConfigCodec.schemaError(error).description)
        } catch {
            throw .invalid(String(describing: error))
        }

        var result = config
        var report = ImportReport(projectName: bundle.project.name)
        var machineIDs: [EntityID: EntityID] = [:]

        for machine in bundle.machines {
            if let same = result.machines.first(where: { $0.id == machine.id && $0.source == machine.source })
                ?? result.machines.first(where: { $0.source == machine.source }) {
                machineIDs[machine.id] = same.id
                report.reusedMachines.append(same.name)
            } else {
                var added = machine
                if result.machine(machine.id) != nil || result.project(machine.id) != nil {
                    added.id = result.unusedID(preferring: machine.id.rawValue)
                }
                result.upsert(added)
                machineIDs[machine.id] = added.id
                report.addedMachines.append(added.name)
            }
        }

        var project = bundle.project
        let taken = result.allIDs
        if taken.contains(project.id) {
            project.id = result.unusedID(preferring: project.name)
        }
        // Keep the user's hotkeys; an imported one could clash.
        project.hotkey = nil
        result.upsert(project)
        for index in project.tunnels.indices {
            var tunnel = project.tunnels[index]
            tunnel.machineID = machineIDs[tunnel.machineID] ?? tunnel.machineID
            if taken.contains(tunnel.id) {
                tunnel.id = result.unusedID(preferring: tunnel.id.rawValue)
            }
            project.tunnels[index] = tunnel
            result.upsert(project)
        }
        for index in project.sites.indices where taken.contains(project.sites[index].id) {
            project.sites[index].id = result.unusedID(preferring: project.sites[index].id.rawValue)
            result.upsert(project)
        }
        return (result, report)
    }
}
