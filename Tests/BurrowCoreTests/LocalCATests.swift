import Foundation
import Security
import Testing
import X509
@testable import BurrowCore

/// A clock tests can move forward.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date()
    var now: Date { lock.withLock { current } }
    func advance(days: Double) { lock.withLock { current += days * 86400 } }
}

/// Everything happens in a temporary directory with an in-memory key (or a
/// uniquely tagged Keychain key), and nothing changes the system's trust.
@Suite struct LocalCATests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "burrow-ca-\(UUID().uuidString)")
    let keys = MemoryRootKeyStore()
    let clock = TestClock()

    func makeCA(keys: RootKeyStore? = nil) -> LocalCA {
        let clock = self.clock
        return LocalCA(keys: keys ?? self.keys, directory: directory, now: { clock.now })
    }

    /// Evaluates `issued` the way Safari would for `host`, with only `root` trusted.
    func verifies(_ issued: IssuedCertificate, root: Certificate, host: String) -> Bool {
        guard let leaf = RootTrust.secCertificate(issued.certificate),
              let anchor = RootTrust.secCertificate(root)
        else { return false }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(leaf, SecPolicyCreateSSL(true, host as CFString), &trust) == errSecSuccess,
              let trust
        else { return false }
        SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        return SecTrustEvaluateWithError(trust, nil)
    }

    // MARK: Root

    @Test func createsARootOnceAndKeepsIt() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let ca = makeCA()
        let (root, created) = try ca.ensureRoot()
        #expect(created)
        let constraints = try #require(try root.extensions.basicConstraints)
        #expect(constraints == .isCertificateAuthority(maxPathLength: 0))
        #expect(try root.extensions.keyUsage == KeyUsage(keyCertSign: true, cRLSign: true))
        #expect(root.subject == root.issuer)
        #expect(root.subject.description.contains("Burrow Local CA"))
        let years = root.notValidAfter.timeIntervalSince(root.notValidBefore) / (365 * 86400)
        #expect(abs(years - 10) < 0.01)
        #expect(FileManager.default.fileExists(atPath: ca.rootURL.path))

        let again = try ca.ensureRoot()
        #expect(!again.created)
        #expect(again.certificate == root)
        // A new instance finds it on disk, with the key still in the store.
        #expect(makeCA().existingRoot() == root)
        // Not trusted: tests never touch the system's trust settings.
        #expect(!RootTrust.isTrusted(root))
    }

    @Test func aLostKeyOrAnOldRootMeansANewRoot() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try makeCA().ensureRoot().certificate
        // Same files, but the key is gone (e.g. deleted from Keychain).
        let (second, created) = try makeCA(keys: MemoryRootKeyStore()).ensureRoot()
        #expect(created && second != first)

        let ca = makeCA()
        let current = try ca.ensureRoot().certificate
        clock.advance(days: 9.5 * 365) // Less than a year left.
        let (renewed, renewedCreated) = try ca.ensureRoot()
        #expect(renewedCreated && renewed != current)
    }

    // MARK: Domain certificates

    @Test func issuesCertificatesSafariWouldAccept() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let ca = makeCA()
        let root = try ca.ensureRoot().certificate
        let issued = try ca.certificate(for: "Dev.Prisgruvan.SE.")
        #expect(issued.domain == "dev.prisgruvan.se")
        #expect(verifies(issued, root: root, host: "dev.prisgruvan.se"))
        #expect(!verifies(issued, root: root, host: "www.prisgruvan.se"))

        let leaf = issued.certificate
        #expect(try leaf.extensions.subjectAlternativeNames == SubjectAlternativeNames([.dnsName("dev.prisgruvan.se")]))
        #expect(try leaf.extensions.extendedKeyUsage == ExtendedKeyUsage([.serverAuth]))
        #expect(try leaf.extensions.basicConstraints == .notCertificateAuthority)
        let days = leaf.notValidAfter.timeIntervalSince(leaf.notValidBefore) / 86400
        #expect(abs(days - 90) < 0.01)

        // The chain is the certificate then the root; the key is PKCS #8.
        #expect(issued.chainPEM.components(separatedBy: "BEGIN CERTIFICATE").count == 3)
        #expect(issued.privateKeyPEM.hasPrefix("-----BEGIN PRIVATE KEY-----"))
    }

    @Test func wildcardsCoverOneLabel() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let ca = makeCA()
        let root = try ca.ensureRoot().certificate
        let issued = try ca.certificate(for: "*.shop.test")
        #expect(verifies(issued, root: root, host: "acme.shop.test"))
        #expect(!verifies(issued, root: root, host: "shop.test"))
        #expect(!verifies(issued, root: root, host: "a.b.shop.test"))
        #expect(FileManager.default.fileExists(
            atPath: directory.appending(path: "certificates/_wildcard.shop.test.pem").path))
    }

    @Test func cachesRenewsAndKeepsKeysPrivate() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let ca = makeCA()
        try ca.ensureRoot()
        let first = try ca.certificate(for: "shop.test")
        #expect(try ca.certificate(for: "shop.test").certificate == first.certificate)
        // Another instance (the next launch) reads it from disk.
        #expect(try makeCA().certificate(for: "shop.test").certificate == first.certificate)

        let keyFile = directory.appending(path: "certificates/shop.test.key").path
        let permissions = try FileManager.default.attributesOfItem(atPath: keyFile)[.posixPermissions] as? Int
        #expect(permissions == 0o600)

        clock.advance(days: 59)
        #expect(try ca.certificate(for: "shop.test").certificate == first.certificate)
        clock.advance(days: 2) // 61 days in: under 30 left, so it's reissued.
        let renewed = try ca.certificate(for: "shop.test")
        #expect(renewed.certificate != first.certificate)
        #expect(renewed.certificate.notValidAfter > first.certificate.notValidAfter)
    }

    @Test func aNewRootReissuesCertificates() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let ca = makeCA()
        try ca.ensureRoot()
        let old = try ca.certificate(for: "shop.test")

        let fresh = makeCA(keys: MemoryRootKeyStore())
        let newRoot = try fresh.ensureRoot().certificate
        let reissued = try fresh.certificate(for: "shop.test")
        #expect(reissued.certificate != old.certificate)
        #expect(verifies(reissued, root: newRoot, host: "shop.test"))
    }

    @Test func refusesBadNamesAndWorkWithoutARoot() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let ca = makeCA()
        #expect(throws: RootKeyError.self) { try ca.certificate(for: "shop.test") }
        try ca.ensureRoot()
        #expect(throws: RootKeyError.self) { try ca.certificate(for: "nodot") }
        #expect(throws: RootKeyError.self) { try ca.certificate(for: "*.se") }
    }

    @Test func removeAllDeletesEverything() throws {
        let ca = makeCA()
        try ca.ensureRoot()
        _ = try ca.certificate(for: "shop.test")
        try ca.removeAll()
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(try keys.load() == nil)
        #expect(ca.existingRoot() == nil)
    }

    // MARK: Keychain key

    @Test func keychainKeySignsAndCantBeExported() throws {
        let store = KeychainRootKeyStore(tag: "io.github.esaiaswestberg.burrow.tests.\(UUID().uuidString)",
                                         label: "Burrow test CA")
        defer {
            try? store.delete()
            try? FileManager.default.removeItem(at: directory)
        }
        #expect(try store.load() == nil)
        let ca = makeCA(keys: store)
        let root = try ca.ensureRoot().certificate
        #expect(try store.load()?.publicKey == root.publicKey)
        #expect(verifies(try ca.certificate(for: "shop.test"), root: root, host: "shop.test"))

        // The key is created non-exportable. macOS 27 enforces that even for
        // Burrow itself; macOS 15 (seen on CI) still lets the creating app
        // export it. Other apps need the user's approval either way (the
        // Keychain access list), so Burrow relies on that and this stays a
        // known issue on older systems rather than a failure.
        var result: CFTypeRef?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(store.tag.utf8),
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecReturnRef as String: true,
        ] as CFDictionary, &result)
        #expect(status == errSecSuccess)
        let key = result as! SecKey
        withKnownIssue("macOS before 27 lets the creating app export a non-extractable key", isIntermittent: true) {
            #expect(SecKeyCopyExternalRepresentation(key, nil) == nil)
        } when: {
            ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 27
        }

        try store.delete()
        #expect(try store.load() == nil)
    }

    // MARK: Other tools

    @Test func bundleHasSystemRootsAndBurrows() throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let ca = makeCA()
        let root = try ca.ensureRoot().certificate
        let bundle = try String(contentsOf: try ca.writeBundle(), encoding: .utf8)
        #expect(bundle.components(separatedBy: "BEGIN CERTIFICATE").count > 20)
        #expect(bundle.hasSuffix(try root.serializeAsPEM().pemString + "\n"))
    }

    @Test func shellLinesQuotePaths() {
        let lines = ToolTrust.shellLines(root: URL(fileURLWithPath: "/Users/a b/root-ca.pem"),
                                         bundle: URL(fileURLWithPath: "/tmp/$x/ca-bundle.pem"))
        #expect(lines[0] == #"export NODE_EXTRA_CA_CERTS="/Users/a b/root-ca.pem"   # Node.js and Bun"#)
        #expect(lines[2].hasPrefix(#"export SSL_CERT_FILE="/tmp/\$x/ca-bundle.pem""#))
        #expect(lines.count == 4)
    }
}
