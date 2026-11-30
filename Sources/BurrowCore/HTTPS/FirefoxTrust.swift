import Foundation

/// Whether Firefox, and browsers built on it, accept Burrow's certificates.
/// They can keep their own list of trusted roots; with
/// `security.enterprise_roots.enabled` (on by default in current versions)
/// they also trust the ones macOS trusts. They read those only when they
/// start, so a running one needs a restart after setup or removal. Burrow
/// only reads their files and never changes them.
public enum FirefoxTrust {
    public static let preference = "security.enterprise_roots.enabled"

    /// Firefox and the browsers built on it, with their folder in
    /// `~/Library/Application Support`.
    public static let knownBrowsers: [(name: String, folder: String)] = [
        ("Firefox", "Firefox"), ("Zen", "zen"), ("LibreWolf", "librewolf"), ("Floorp", "Floorp"), ("Waterfox", "Waterfox"),
    ]

    public struct Browser: Hashable, Sendable {
        public var name: String
        public var profiles: [Profile]
    }

    /// The Firefox-based browsers set up on this Mac, with their profiles.
    public static func installedBrowsers(
        in support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    ) -> [Browser] {
        knownBrowsers.compactMap { browser in
            let profiles = profiles(in: support.appending(path: browser.folder))
            return profiles.isEmpty ? nil : Browser(name: browser.name, profiles: profiles)
        }
    }

    /// "Zen", "Firefox and Zen", "Firefox, Zen and Floorp".
    public static func names(_ browsers: [Browser]) -> String {
        let names = browsers.map(\.name)
        guard names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    public struct Profile: Hashable, Sendable {
        public var name: String
        /// The preference's value if a profile sets it; nil means Firefox's default.
        public var usesSystemRoots: Bool?
    }

    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/Firefox")
    }

    /// The profiles listed in `profiles.ini`; empty if Firefox isn't set up.
    public static func profiles(in directory: URL = defaultDirectory) -> [Profile] {
        guard let ini = try? String(contentsOf: directory.appending(path: "profiles.ini"), encoding: .utf8) else { return [] }
        var result: [Profile] = []
        var section: [String: String] = [:]
        var inProfile = false

        func finish() {
            defer { section = [:] }
            guard inProfile, let path = section["Path"] else { return }
            let folder = section["IsRelative"] == "0"
                ? URL(fileURLWithPath: path) : directory.appending(path: path)
            result.append(Profile(name: section["Name"] ?? folder.lastPathComponent, usesSystemRoots: setting(in: folder)))
        }
        for rawLine in ini.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                finish()
                inProfile = line.hasPrefix("[Profile")
            } else if let equals = line.firstIndex(of: "=") {
                section[String(line[..<equals])] = String(line[line.index(after: equals)...])
            }
        }
        finish()
        return result
    }

    /// The preference from `user.js` (which wins) or `prefs.js`.
    static func setting(in profile: URL) -> Bool? {
        for file in ["user.js", "prefs.js"] {
            guard let text = try? String(contentsOf: profile.appending(path: file), encoding: .utf8) else { continue }
            for line in text.split(whereSeparator: \.isNewline) where line.contains("\"\(preference)\"") {
                if line.contains("true") { return true }
                if line.contains("false") { return false }
            }
        }
        return nil
    }
}
