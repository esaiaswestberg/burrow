/// Why a config file couldn't be loaded or saved.
public enum ConfigError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The file isn't valid YAML.
    case syntax(String)
    /// Valid YAML, but it doesn't match Burrow's schema.
    case schema(path: String, message: String)
    /// Written by a newer Burrow.
    case unsupportedVersion(Int)
    /// Parsed fine but failed validation.
    case invalid([ConfigIssue])
    /// Reading or writing the file failed.
    case io(String)

    public var description: String {
        switch self {
        case .syntax(let message):
            "Invalid YAML: \(message)"
        case .schema(let path, let message):
            path.isEmpty ? message : "\(path): \(message)"
        case .unsupportedVersion(let version):
            "Config version \(version) is newer than this Burrow supports (\(BurrowConfig.currentVersion)). Update Burrow."
        case .invalid(let issues):
            issues.map(\.description).joined(separator: "\n")
        case .io(let message):
            message
        }
    }
}
