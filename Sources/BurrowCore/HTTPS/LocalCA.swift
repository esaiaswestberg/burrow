import Crypto
import Foundation
import SwiftASN1
import X509

/// Burrow's own certificate authority for local HTTPS: a root certificate
/// that macOS is asked to trust, and short-lived certificates for each
/// served domain, signed by it.
///
/// Files, in ``directory`` (`~/Library/Application Support/Burrow/LocalHTTPS`):
/// - `root-ca.pem`: the root certificate (public; other tools can point at it)
/// - `ca-bundle.pem`: the system's roots plus Burrow's, for tools that take one bundle
/// - `certificates/<domain>.pem` and `.key`: issued certificates and their keys
///
/// The root's private key stays in the ``RootKeyStore`` (Keychain in the app).
/// Thread-safe: the proxy asks for certificates from its own threads.
public final class LocalCA: @unchecked Sendable {
    public static let rootLifetime: TimeInterval = 10 * 365 * 86400
    /// A root with less than this left is replaced (and needs trusting again).
    public static let rootRenewal: TimeInterval = 365 * 86400
    public static let leafLifetime: TimeInterval = 90 * 86400
    /// Certificates with less than this left are reissued.
    public static let leafRenewal: TimeInterval = 30 * 86400

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Burrow/LocalHTTPS", directoryHint: .isDirectory)
    }

    public let directory: URL
    private let keys: RootKeyStore
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var root: (certificate: Certificate, key: Certificate.PrivateKey)?
    private var issued: [String: IssuedCertificate] = [:]

    public init(keys: RootKeyStore, directory: URL = LocalCA.defaultDirectory,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.keys = keys
        self.directory = directory
        self.now = now
    }

    public var rootURL: URL { directory.appending(path: "root-ca.pem") }
    public var bundleURL: URL { directory.appending(path: "ca-bundle.pem") }
    var certificatesDirectory: URL { directory.appending(path: "certificates", directoryHint: .isDirectory) }

    // MARK: Root

    /// The root certificate, if one exists and its key is still in the store.
    public func existingRoot() -> Certificate? {
        lock.withLock { try? loadRoot()?.certificate }
    }

    /// The root certificate, created on first use or when it's close to
    /// expiring. `created` tells the caller macOS must be asked to trust it.
    @discardableResult
    public func ensureRoot() throws -> (certificate: Certificate, created: Bool) {
        try lock.withLock {
            if let root = try loadRoot(), root.certificate.notValidAfter.timeIntervalSince(now()) > Self.rootRenewal {
                return (root.certificate, false)
            }
            let root = try createRoot()
            return (root.certificate, true)
        }
    }

    /// Deletes the root, its key and every issued certificate. Trust settings
    /// are separate: see ``RootTrust``.
    public func removeAll() throws {
        try lock.withLock {
            try keys.delete()
            root = nil
            issued = [:]
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func loadRoot() throws -> (certificate: Certificate, key: Certificate.PrivateKey)? {
        if let root { return root }
        guard let pem = try? String(contentsOf: rootURL, encoding: .utf8),
              let certificate = try? Certificate(pemEncoded: pem),
              let key = try keys.load(),
              key.publicKey == certificate.publicKey
        else { return nil }
        root = (certificate, key)
        return root
    }

    private func createRoot() throws -> (certificate: Certificate, key: Certificate.PrivateKey) {
        let key = try keys.create()
        let start = now().addingTimeInterval(-3600)
        let name = try DistinguishedName {
            CommonName("Burrow Local CA (\(Self.owner))")
            OrganizationName("Burrow")
            OrganizationalUnitName("Local HTTPS for \(Self.owner)")
        }
        let certificate = try KeychainAccess.serialized { try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: key.publicKey,
            notValidBefore: start,
            notValidAfter: start.addingTimeInterval(Self.rootLifetime),
            issuer: name,
            subject: name,
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                SubjectKeyIdentifier(hash: key.publicKey)
            },
            issuerPrivateKey: key
        ) }
        try writeFile(try certificate.serializeAsPEM().pemString, to: rootURL, private: false)
        // Certificates from an older root would no longer be trusted.
        try? FileManager.default.removeItem(at: certificatesDirectory)
        issued = [:]
        root = (certificate, key)
        return (certificate, key)
    }

    /// `user@host`, so several Macs' roots can be told apart in Keychain Access.
    static var owner: String {
        let host = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return "\(NSUserName())@\(host)"
    }

    // MARK: Domain certificates

    /// A certificate for `domain` (wildcards included), signed by the root.
    /// Reuses a cached one while it has more than ``leafRenewal`` left.
    public func certificate(for domain: String) throws -> IssuedCertificate {
        let domain = DomainName.normalize(domain)
        if let problem = DomainName.problem(domain) {
            throw RootKeyError(description: "Can't issue a certificate for \"\(domain)\": \(problem)")
        }
        return try lock.withLock {
            guard let root = try loadRoot() else {
                throw RootKeyError(description: "There's no local CA yet")
            }
            if let cached = issued[domain] ?? readCached(domain, root: root.certificate), isFresh(cached, root: root.certificate) {
                issued[domain] = cached
                return cached
            }
            let fresh = try issue(domain, root: root)
            issued[domain] = fresh
            return fresh
        }
    }

    private func isFresh(_ issued: IssuedCertificate, root: Certificate) -> Bool {
        issued.certificate.notValidAfter.timeIntervalSince(now()) > Self.leafRenewal
            && issued.certificate.notValidBefore <= now()
            && issued.certificate.issuer == root.subject
            && root.publicKey.isValidSignature(issued.certificate.signature, for: issued.certificate)
    }

    private func issue(_ domain: String, root: (certificate: Certificate, key: Certificate.PrivateKey)) throws
        -> IssuedCertificate {
        let leafKey = P256.Signing.PrivateKey()
        let publicKey = Certificate.PublicKey(leafKey.publicKey)
        let start = now().addingTimeInterval(-3600) // Tolerate a clock that's slightly behind.
        let rootKeyID = try root.certificate.extensions.subjectKeyIdentifier?.keyIdentifier
        // Signing with a Keychain key is a Keychain call too.
        let certificate = try KeychainAccess.serialized { try Certificate(
            version: .v3,
            serialNumber: Certificate.SerialNumber(),
            publicKey: publicKey,
            notValidBefore: start,
            notValidAfter: start.addingTimeInterval(Self.leafLifetime),
            issuer: root.certificate.subject,
            subject: try DistinguishedName {
                CommonName(domain)
                OrganizationName("Burrow")
            },
            signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
                SubjectAlternativeNames([.dnsName(domain)])
                SubjectKeyIdentifier(hash: publicKey)
                if let rootKeyID { AuthorityKeyIdentifier(keyIdentifier: rootKeyID) }
            },
            issuerPrivateKey: root.key
        ) }
        let result = IssuedCertificate(domain: domain, certificate: certificate,
                                       chainPEM: try certificate.serializeAsPEM().pemString + "\n"
                                           + root.certificate.serializeAsPEM().pemString + "\n",
                                       privateKeyPEM: leafKey.pemRepresentation)
        let base = certificatesDirectory.appending(path: Self.fileName(for: domain))
        try writeFile(result.chainPEM, to: base.appendingPathExtension("pem"), private: false)
        try writeFile(result.privateKeyPEM, to: base.appendingPathExtension("key"), private: true)
        return result
    }

    private func readCached(_ domain: String, root: Certificate) -> IssuedCertificate? {
        let base = certificatesDirectory.appending(path: Self.fileName(for: domain))
        guard let chain = try? String(contentsOf: base.appendingPathExtension("pem"), encoding: .utf8),
              let keyPEM = try? String(contentsOf: base.appendingPathExtension("key"), encoding: .utf8),
              let leafPEM = try? PEMDocument.parseMultiple(pemString: chain).first,
              let certificate = try? Certificate(pemDocument: leafPEM),
              let key = try? P256.Signing.PrivateKey(pemRepresentation: keyPEM),
              Certificate.PublicKey(key.publicKey) == certificate.publicKey,
              (try? certificate.extensions.subjectAlternativeNames)??.contains(.dnsName(domain)) == true
        else { return nil }
        return IssuedCertificate(domain: domain, certificate: certificate, chainPEM: chain, privateKeyPEM: keyPEM)
    }

    /// `*.shop.test` → `_wildcard.shop.test`; names are already restricted to
    /// letters, digits, hyphens and dots.
    static func fileName(for domain: String) -> String {
        domain.hasPrefix("*.") ? "_wildcard" + domain.dropFirst() : domain
    }

    // MARK: Files

    private func writeFile(_ text: String, to url: URL, private isPrivate: Bool) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let data = Data(text.utf8)
        // Create with the final permissions, so a key is never briefly readable.
        FileManager.default.createFile(atPath: url.path, contents: nil,
                                       attributes: [.posixPermissions: isPrivate ? 0o600 : 0o644])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: isPrivate ? 0o600 : 0o644], ofItemAtPath: url.path)
    }
}

/// A served domain's certificate, ready for the TLS listener.
public struct IssuedCertificate: Sendable {
    public var domain: String
    public var certificate: Certificate
    /// The certificate followed by the root, PEM.
    public var chainPEM: String
    /// The certificate's P-256 private key, PKCS #8 PEM.
    public var privateKeyPEM: String
}
