import Crypto
import Foundation
import Security
import X509

/// Where the local root certificate's private key lives.
public protocol RootKeyStore: Sendable {
    /// The existing key, if any.
    func load() throws -> Certificate.PrivateKey?
    /// Creates a new key, replacing any existing one.
    func create() throws -> Certificate.PrivateKey
    func delete() throws
}

public struct RootKeyError: Error, CustomStringConvertible {
    public var description: String
}

/// Keeps the key in the login Keychain as a non-extractable P-256 key: it can
/// sign, but its private part can't be copied out of Keychain.
///
/// How firmly macOS enforces "non-extractable" for the app that created the
/// key varies: macOS 27 refuses to export it, macOS 15 still lets Burrow
/// itself export it. Other apps can't use or read the key without the user's
/// approval (the Keychain access list), which is the protection Burrow
/// relies on. A Secure Enclave key would be stronger; that was considered and
/// left out (it doesn't survive moving to a new Mac, and CI can't test it).
public struct KeychainRootKeyStore: RootKeyStore {
    /// Identifies the key; tests use their own.
    public var tag: String
    public var label: String

    public init(tag: String = BurrowInfo.bundleIdentifier + ".local-ca",
                label: String = "Burrow Local CA") {
        self.tag = tag
        self.label = label
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8),
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
    }

    public func load() throws -> Certificate.PrivateKey? {
        try KeychainAccess.serialized { try loadUnlocked() }
    }

    private func loadUnlocked() throws -> Certificate.PrivateKey? {
        var q = query
        q[kSecReturnRef as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let result, CFGetTypeID(result) == SecKeyGetTypeID() else {
            throw RootKeyError(description: "Couldn't read the local CA key from Keychain: \(Self.message(status))")
        }
        return try Certificate.PrivateKey(result as! SecKey)
    }

    public func create() throws -> Certificate.PrivateKey {
        try KeychainAccess.serialized { try createUnlocked() }
    }

    private func createUnlocked() throws -> Certificate.PrivateKey {
        try delete()
        // The file-based login keychain only honours "not extractable" at the
        // top level; inside kSecPrivateKeyAttrs alone the key stays exportable.
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrLabel as String: label,
            kSecAttrIsExtractable as String: false,
            kSecAttrIsSensitive as String: true,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrIsExtractable as String: false,
                kSecAttrIsSensitive as String: true,
                kSecAttrApplicationTag as String: Data(tag.utf8),
                kSecAttrLabel as String: label,
            ] as [String: Any],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            let reason = error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown error"
            throw RootKeyError(description: "Couldn't create the local CA key in Keychain: \(reason)")
        }
        return try Certificate.PrivateKey(key)
    }

    public func delete() throws {
        try KeychainAccess.serialized { try deleteUnlocked() }
    }

    private func deleteUnlocked() throws {
        // A key pair's public half carries the same tag; remove both.
        for keyClass in [kSecAttrKeyClassPrivate, kSecAttrKeyClassPublic] {
            var q = query
            q[kSecAttrKeyClass as String] = keyClass
            let status = SecItemDelete(q as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw RootKeyError(description: "Couldn't delete the local CA key: \(Self.message(status))")
            }
        }
    }

    static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)"
    }
}

/// An in-memory key, for tests and previews.
public final class MemoryRootKeyStore: RootKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: P256.Signing.PrivateKey?

    public init() {}

    public func load() throws -> Certificate.PrivateKey? {
        lock.withLock { key.map(Certificate.PrivateKey.init) }
    }

    public func create() throws -> Certificate.PrivateKey {
        lock.withLock {
            let new = P256.Signing.PrivateKey()
            key = new
            return Certificate.PrivateKey(new)
        }
    }

    public func delete() throws {
        lock.withLock { key = nil }
    }
}
