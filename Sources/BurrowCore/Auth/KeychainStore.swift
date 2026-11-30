import Foundation
import Security

/// Saved passwords and key passphrases, one of each per machine, in the
/// login Keychain. Never written to the config file.
public struct KeychainStore: Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case password
        case passphrase
    }

    /// Keychain service; tests use their own so they never touch real items.
    public var service: String

    public init(service: String = BurrowInfo.bundleIdentifier) {
        self.service = service
    }

    static func account(_ machine: EntityID, _ kind: Kind) -> String {
        "\(machine.rawValue).\(kind.rawValue)"
    }

    private func query(_ machine: EntityID, _ kind: Kind) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account(machine, kind),
        ]
    }

    public func read(_ machine: EntityID, _ kind: Kind) -> String? {
        KeychainAccess.serialized { readUnlocked(machine, kind) }
    }

    private func readUnlocked(_ machine: EntityID, _ kind: Kind) -> String? {
        var query = query(machine, kind)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func contains(_ machine: EntityID, _ kind: Kind) -> Bool {
        var query = query(machine, kind)
        query[kSecReturnAttributes as String] = true
        return KeychainAccess.serialized { SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess }
    }

    /// Saves or replaces the secret. `label` is what Keychain Access shows.
    public func save(_ secret: String, for machine: EntityID, _ kind: Kind, label: String) throws {
        try KeychainAccess.serialized { try saveUnlocked(secret, for: machine, kind, label: label) }
    }

    private func saveUnlocked(_ secret: String, for machine: EntityID, _ kind: Kind, label: String) throws {
        let data = Data(secret.utf8)
        let status = SecItemUpdate(query(machine, kind) as CFDictionary,
                                   [kSecValueData as String: data, kSecAttrLabel as String: label] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query(machine, kind)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = label
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw KeychainError(status: added) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    public func delete(_ machine: EntityID, _ kind: Kind) {
        _ = KeychainAccess.serialized { SecItemDelete(query(machine, kind) as CFDictionary) }
    }

    public func deleteAll(for machine: EntityID) {
        for kind in Kind.allCases { delete(machine, kind) }
    }

    public struct KeychainError: Error, CustomStringConvertible {
        public var status: OSStatus
        public var description: String {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
        }
    }
}
