import Darwin
import Foundation

/// Reads ~/.ssh/config: the Host aliases to offer for import, and what ssh
/// resolves a host to (via `ssh -G`, which is authoritative).
public enum SSHConfigReader {
    public static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/config")
    }

    /// Concrete Host aliases in the file and everything it Includes, in order,
    /// without duplicates. Patterns (`*`, `?`, `!`) aren't hosts you can pick.
    public static func hostAliases(in url: URL = defaultConfigURL) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        var visited: Set<String> = []
        collect(url, into: &result, seen: &seen, visited: &visited, depth: 0)
        return result
    }

    private static func collect(_ url: URL, into result: inout [String], seen: inout Set<String>,
                                visited: inout Set<String>, depth: Int) {
        let path = url.resolvingSymlinksInPath().path
        guard depth < 16, visited.insert(path).inserted,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }

        for (keyword, arguments) in directives(in: text) {
            switch keyword {
            case "host":
                for alias in arguments where !alias.contains(where: { "*?!".contains($0) }) {
                    if seen.insert(alias).inserted { result.append(alias) }
                }
            case "include":
                for pattern in arguments {
                    for included in expand(pattern, relativeTo: url.deletingLastPathComponent()) {
                        collect(included, into: &result, seen: &seen, visited: &visited, depth: depth + 1)
                    }
                }
            default:
                break
            }
        }
    }

    /// `(keyword, arguments)` for each line, with comments stripped, keywords
    /// lowercased and `Key=Value` / quoted arguments handled like ssh does.
    static func directives(in text: String) -> [(String, [String])] {
        text.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            var words = tokenize(line)
            guard !words.isEmpty else { return nil }
            var keyword = words.removeFirst()
            if let equals = keyword.firstIndex(of: "=") {
                let value = String(keyword[keyword.index(after: equals)...])
                keyword = String(keyword[..<equals])
                if !value.isEmpty { words.insert(value, at: 0) }
            } else if words.first == "=" {
                words.removeFirst()
            } else if let first = words.first, first.hasPrefix("=") {
                words[0] = String(first.dropFirst())
            }
            return (keyword.lowercased(), words)
        }
    }

    private static func tokenize(_ line: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quoted = false
        for character in line {
            if character == "\"" {
                quoted.toggle()
            } else if character.isWhitespace, !quoted {
                if !current.isEmpty { words.append(current); current = "" }
            } else if character == "#", !quoted, current.isEmpty {
                break // Comment after the directive.
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// Include paths: `~` expanded, relative paths taken from ~/.ssh, globs expanded.
    private static func expand(_ pattern: String, relativeTo directory: URL) -> [URL] {
        var path = (pattern as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = directory.appending(path: path).path }
        var matches = glob_t()
        defer { globfree(&matches) }
        guard glob(path, 0, nil, &matches) == 0 else { return [] }
        return (0..<Int(matches.gl_pathc)).compactMap { index in
            matches.gl_pathv[index].map { URL(fileURLWithPath: String(cString: $0)) }
        }.sorted { $0.path < $1.path }
    }

    // MARK: ssh -G

    /// What ssh would use for a machine, from `ssh -G` (first value per key).
    public struct Resolved: Sendable, Equatable {
        public var values: [String: [String]]

        public func first(_ key: String) -> String? { values[key.lowercased()]?.first }

        public var hostname: String? { first("hostname") }
        public var user: String? { first("user") }
        public var port: String? { first("port") }
        public var identityFiles: [String] { values["identityfile"] ?? [] }
        public var proxyJump: String? { first("proxyjump").flatMap { $0 == "none" ? nil : $0 } }
    }

    static func parseResolved(_ output: String) -> Resolved {
        var values: [String: [String]] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            values[parts[0].lowercased(), default: []].append(parts[1])
        }
        return Resolved(values: values)
    }

    /// Runs `ssh -G` with the same host arguments Burrow would use.
    public static func resolve(_ machine: Machine, sshPath: String) async -> Resolved? {
        let builder = SSHCommandBuilder(machine: machine, controlPath: "/dev/null")
        guard let result = try? await ProcessRunner.run(sshPath, ["-G"] + builder.hostArguments(),
                                                         timeout: .seconds(5)),
              result.status == 0
        else { return nil }
        return parseResolved(result.stdout)
    }
}
