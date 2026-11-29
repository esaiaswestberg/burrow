import Foundation

/// A `host:port` pair, written in config as a single string.
///
/// IPv6 hosts use brackets: `[::1]:5432`.
public struct HostPort: Hashable, Sendable, Codable, CustomStringConvertible {
    public var host: String
    public var port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case malformed(String)

        public var description: String {
            switch self {
            case .malformed(let value):
                "expected host:port (or [ipv6]:port), got \"\(value)\""
            }
        }
    }

    public init(parsing string: String) throws(ParseError) {
        let value = string.trimmingCharacters(in: .whitespaces)
        let host: Substring
        let portText: Substring

        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]"),
                  value[value.index(after: close)...].hasPrefix(":")
            else { throw .malformed(string) }
            host = value[value.index(after: value.startIndex)..<close]
            portText = value[value.index(close, offsetBy: 2)...]
        } else {
            // Exactly one colon; an unbracketed IPv6 address is ambiguous.
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw .malformed(string) }
            host = parts[0]
            portText = parts[1]
        }

        guard !host.isEmpty, let port = Int(portText) else { throw .malformed(string) }
        self.host = String(host)
        self.port = port
    }

    /// The form ssh expects inside `-L`/`-R` specs, and the form written to config.
    public var description: String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        do {
            try self.init(parsing: text)
        } catch {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: error.description)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
