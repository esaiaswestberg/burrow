import Yams

/// Converts between `config.yaml` text and ``BurrowConfig``.
public enum ConfigCodec {
    public struct Decoded: Sendable {
        public var config: BurrowConfig
        /// How many machines, projects or tunnels had no id and got a new one.
        /// When this is above zero the file should be written back so the ids stay stable.
        public var generatedIDCount: Int
    }

    static let header = """
        # Burrow configuration. Burrow reloads this file whenever it changes.
        # Saving from the Burrow app rewrites the file and drops other comments.
        # Reference: https://github.com/esaiaswestberg/burrow/blob/main/docs/config.sample.yaml

        """

    /// Written on first launch, when no config file exists yet.
    public static let starterTemplate = header + """
        version: \(BurrowConfig.currentVersion)
        machines: []
        projects: []

        """

    public static func decode(_ yaml: String) throws(ConfigError) -> Decoded {
        let node: Node?
        do {
            node = try Yams.compose(yaml: yaml)
        } catch {
            throw .syntax(String(describing: error))
        }
        // An empty file (or one with only comments) is an empty config.
        guard var node else {
            return Decoded(config: BurrowConfig(), generatedIDCount: 0)
        }
        guard node.mapping != nil else {
            throw .schema(path: "", message: "the top level must be a mapping (version, preferences, machines, projects)")
        }

        node = try migrate(node)

        let tracker = GeneratedIDTracker()
        do {
            let config = try YAMLDecoder().decode(
                BurrowConfig.self, from: node, userInfo: [GeneratedIDTracker.userInfoKey: tracker])
            return Decoded(config: config, generatedIDCount: tracker.count)
        } catch let error as DecodingError {
            throw schemaError(error)
        } catch {
            throw .schema(path: "", message: String(describing: error))
        }
    }

    public static func encode(_ config: BurrowConfig) throws(ConfigError) -> String {
        do {
            return header + (try YAMLEncoder().encode(config))
        } catch {
            throw .io("Couldn't encode config: \(error)")
        }
    }

    /// Upgrades older schema versions in place before decoding. Each future
    /// schema change adds a `case n:` step that rewrites the node to version n+1.
    static func migrate(_ node: Node) throws(ConfigError) -> Node {
        let version = node["version"]?.int ?? BurrowConfig.currentVersion
        guard version <= BurrowConfig.currentVersion else {
            throw .unsupportedVersion(version)
        }
        guard version >= 1 else {
            throw .schema(path: "version", message: "must be 1 or higher")
        }
        // Only version 1 exists so far; nothing to migrate.
        return node
    }

    /// Turns Swift's DecodingError into a message with a readable path like
    /// `projects[0].tunnels[2].local.port`.
    static func schemaError(_ error: DecodingError) -> ConfigError {
        switch error {
        case .keyNotFound(let key, let context):
            let path = formatPath(context.codingPath + [key])
            let message = context.debugDescription.hasPrefix("No value associated")
                ? "is required" : context.debugDescription
            return .schema(path: path, message: message)
        case .typeMismatch(let type, let context):
            return .schema(path: formatPath(context.codingPath), message: "expected \(describe(type))")
        case .valueNotFound(let type, let context):
            return .schema(path: formatPath(context.codingPath), message: "expected \(describe(type)), found nothing")
        case .dataCorrupted(let context):
            return .schema(path: formatPath(context.codingPath), message: context.debugDescription)
        @unknown default:
            return .schema(path: "", message: String(describing: error))
        }
    }

    static func formatPath(_ path: [any CodingKey]) -> String {
        var result = ""
        for key in path {
            if let index = key.intValue {
                result += "[\(index)]"
            } else {
                result += result.isEmpty ? key.stringValue : ".\(key.stringValue)"
            }
        }
        return result
    }

    private static func describe(_ type: Any.Type) -> String {
        switch type {
        case is Int.Type: "a number"
        case is Bool.Type: "true or false"
        case is String.Type: "text"
        default: "\(type)"
        }
    }
}
