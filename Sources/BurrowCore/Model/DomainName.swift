/// Rules for the domains Burrow serves over HTTPS.
public enum DomainName {
    /// Suffixes that can never be real sites on the internet (RFC 2606, 6761,
    /// 8375 and ICANN's `.internal`), so using them hides nothing.
    public static let reservedSuffixes = ["test", "localhost", "example", "invalid", "internal", "home.arpa"]

    /// Lowercase, trimmed, without a trailing dot.
    public static func normalize(_ domain: String) -> String {
        var value = domain.trimmingCharacters(in: .whitespaces).lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }

    /// Whether it's a one-label wildcard like `*.dev.prisgruvan.se`.
    public static func isWildcard(_ domain: String) -> Bool {
        normalize(domain).hasPrefix("*.")
    }

    /// The domain without a leading `*.`.
    public static func base(_ domain: String) -> String {
        let value = normalize(domain)
        return value.hasPrefix("*.") ? String(value.dropFirst(2)) : value
    }

    /// Why `domain` can't be served, or nil if it's fine.
    public static func problem(_ domain: String) -> String? {
        let value = normalize(domain)
        if value.isEmpty { return "must not be empty" }
        if !value.allSatisfy(\.isASCII) {
            return "use the ASCII (punycode) form, e.g. xn--prisgrva-x2a.se"
        }
        if value.hasPrefix("*") && !value.hasPrefix("*.") || value.dropFirst().contains("*") {
            return "a wildcard must be the whole first label, like *.dev.example.test"
        }
        let name = base(value)
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        if labels.contains(where: \.isEmpty) { return "has an empty label (two dots in a row?)" }
        // Also rules out bare "localhost" and wildcards on a top-level domain ("*.se").
        if labels.count < 2 { return "needs at least two labels, like myapp.test" }
        if name.count > 253 { return "is longer than 253 characters" }
        if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) { return "looks like an IP address; use a name" }
        for label in labels {
            if label.count > 63 { return "\"\(label)\" is longer than 63 characters" }
            if !label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
                return "\"\(label)\" may only contain letters, digits and hyphens"
            }
            if label.hasPrefix("-") || label.hasSuffix("-") { return "\"\(label)\" can't start or end with a hyphen" }
        }
        return nil
    }

    /// Whether the domain could be a real site (not under a reserved suffix).
    public static func mayBeReal(_ domain: String) -> Bool {
        let name = base(domain)
        return !reservedSuffixes.contains { name == $0 || name.hasSuffix("." + $0) }
    }

    /// Whether `host` (a request's host, normalized) is matched by `domain`.
    /// A wildcard covers exactly one more label, like a TLS certificate.
    public static func matches(_ domain: String, host: String) -> Bool {
        let pattern = normalize(domain)
        guard pattern.hasPrefix("*.") else { return pattern == host }
        let suffix = String(pattern.dropFirst(1)) // ".dev.example.test"
        guard host.hasSuffix(suffix) else { return false }
        let label = host.dropLast(suffix.count)
        return !label.isEmpty && !label.contains(".")
    }
}
