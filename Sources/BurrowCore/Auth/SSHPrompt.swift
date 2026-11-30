import Foundation

/// What ssh is asking for, recognized from its prompt text. The strings match
/// OpenSSH 10.x; anything unrecognized is treated as a keyboard-interactive
/// question (e.g. a 2FA code) and shown as-is.
public enum SSHPrompt: Hashable, Sendable {
    /// "deploy@db's password: " or the PAM form "(deploy@db) Password: ".
    case password(account: String?)
    /// "Enter passphrase for key '/Users/me/.ssh/id_ed25519': ". ssh may cut the path short.
    case passphrase(keyPath: String?)
    /// First connection to a host whose key isn't in known_hosts yet.
    case hostKey(HostKeyQuestion)
    /// A yes/no question (SSH_ASKPASS_PROMPT=confirm).
    case confirm(String)
    /// A message that needs no answer (SSH_ASKPASS_PROMPT=none).
    case message(String)
    /// Anything else the server asks: one-time codes, security questions.
    case keyboardInteractive(String)

    public struct HostKeyQuestion: Hashable, Sendable {
        /// e.g. "[127.0.0.1]:22999" or "db.example.com".
        public var host: String
        /// e.g. "ED25519".
        public var keyType: String
        /// e.g. "SHA256:iPdf2bLl0uNqXaXHDPUTOxJYvMOQP+Fuu62Qgf52TsM".
        public var fingerprint: String
    }

    /// The Keychain slot a saved answer goes in, if this kind can be saved.
    public var secretKind: KeychainStore.Kind? {
        switch self {
        case .password: .password
        case .passphrase: .passphrase
        default: nil
        }
    }

    public static func classify(_ text: String, promptType: String?) -> SSHPrompt {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch promptType {
        case "confirm": return .confirm(trimmed)
        case "none": return .message(trimmed)
        default: break
        }

        if trimmed.contains("The authenticity of host"), trimmed.contains("continue connecting") {
            let host = capture(#"authenticity of host '([^' ]+)"#, in: trimmed) ?? "unknown host"
            let keyType = capture(#"(\S+) key fingerprint is:?"#, in: trimmed) ?? "unknown"
            let fingerprint = capture(#"key fingerprint is:? (\S+)"#, in: trimmed) ?? ""
            return .hostKey(HostKeyQuestion(host: host, keyType: keyType, fingerprint: fingerprint))
        }
        if trimmed.hasPrefix("Enter passphrase for key") {
            return .passphrase(keyPath: capture(#"key '([^']*)'?"#, in: trimmed))
        }
        // "user@host's password:" and "(user@host) Password:"
        if trimmed.lowercased().hasSuffix("password:") {
            let account = capture(#"^(\S+@\S+?)'s password:$"#, in: trimmed)
                ?? capture(#"^\((\S+@\S+)\) Password:$"#, in: trimmed)
            return .password(account: account)
        }
        return .keyboardInteractive(trimmed)
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return String(text[range])
    }
}
