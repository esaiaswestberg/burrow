import Foundation
import Security
import SwiftASN1
import X509

/// Whether macOS trusts Burrow's root, and changing that. Trusting covers
/// Safari, Chrome and everything else that uses the system's trust settings.
public enum RootTrust {
    public struct TrustError: Error, CustomStringConvertible, Equatable {
        public var status: OSStatus
        public var cancelled: Bool { status == errAuthorizationCanceled || status == errSecUserCanceled }
        public var description: String {
            cancelled ? "You cancelled trusting Burrow's certificate."
                : "macOS didn't trust Burrow's certificate: \((SecCopyErrorMessageString(status, nil) as String?) ?? "error \(status)")"
        }
    }

    /// Whether macOS currently accepts certificates issued by `root`.
    public static func isTrusted(_ root: Certificate) -> Bool {
        guard let certificate = secCertificate(root) else { return false }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust
        else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    /// Adds the root to the login keychain (so it appears in Keychain Access)
    /// and trusts it for this user. macOS asks for the user's password.
    public static func trust(_ root: Certificate) throws(TrustError) {
        guard let certificate = secCertificate(root) else { throw TrustError(status: errSecParam) }
        let added = KeychainAccess.serialized {
            SecItemAdd([
                kSecClass as String: kSecClassCertificate,
                kSecValueRef as String: certificate,
                kSecAttrLabel as String: "Burrow Local CA",
            ] as CFDictionary, nil)
        }
        guard added == errSecSuccess || added == errSecDuplicateItem else { throw TrustError(status: added) }
        // No settings dictionary means "always trust" for every use. Not under
        // KeychainAccess: macOS asks for the password here, which can take a while.
        let status = SecTrustSettingsSetTrustSettings(certificate, .user, nil)
        guard status == errSecSuccess else { throw TrustError(status: status) }
    }

    /// Stops trusting the root and removes it from the login keychain.
    public static func untrust(_ root: Certificate) throws(TrustError) {
        guard let certificate = secCertificate(root) else { return }
        let status = SecTrustSettingsRemoveTrustSettings(certificate, .user)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TrustError(status: status) }
        let deleted = KeychainAccess.serialized {
            SecItemDelete([
                kSecClass as String: kSecClassCertificate,
                kSecMatchItemList as String: [certificate],
            ] as CFDictionary)
        }
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw TrustError(status: deleted) }
    }

    static func secCertificate(_ certificate: Certificate) -> SecCertificate? {
        var serializer = DER.Serializer()
        guard (try? serializer.serialize(certificate)) != nil else { return nil }
        return SecCertificateCreateWithData(nil, Data(serializer.serializedBytes) as CFData)
    }
}

/// Making tools that don't use macOS's trust settings accept Burrow's
/// certificates: Firefox (checked separately), Node, Bun, Deno, curl, Python.
public enum ToolTrust {
    /// Lines for a shell profile. Node, Bun and Deno add the root to their
    /// own roots. Tools that take one bundle get the system's roots plus
    /// Burrow's, since the variable replaces their default.
    public static func shellLines(root: URL, bundle: URL) -> [String] {
        [
            "export NODE_EXTRA_CA_CERTS=\(quoted(root.path))   # Node.js and Bun",
            "export DENO_CERT=\(quoted(root.path))   # Deno",
            "export SSL_CERT_FILE=\(quoted(bundle.path))   # curl, Python, Ruby and other OpenSSL tools",
            "export REQUESTS_CA_BUNDLE=\(quoted(bundle.path))   # Python requests",
        ]
    }

    static func quoted(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$").replacingOccurrences(of: "`", with: "\\`") + "\""
    }

    /// The system's root certificates as PEM: `/etc/ssl/cert.pem`, or the
    /// trust store's anchors if that file is missing.
    static func systemRootsPEM() -> String {
        if let pem = try? String(contentsOfFile: "/etc/ssl/cert.pem", encoding: .utf8), pem.contains("BEGIN CERTIFICATE") {
            return pem
        }
        var anchors: CFArray?
        guard SecTrustCopyAnchorCertificates(&anchors) == errSecSuccess,
              let certificates = anchors as? [SecCertificate]
        else { return "" }
        return certificates.compactMap { certificate in
            let der = SecCertificateCopyData(certificate) as Data
            return try? PEMDocument(type: "CERTIFICATE", derBytes: Array(der)).pemString
        }.joined(separator: "\n") + "\n"
    }
}

extension LocalCA {
    /// Writes `ca-bundle.pem`: the system's roots followed by Burrow's root.
    @discardableResult
    public func writeBundle() throws -> URL {
        let (root, _) = try ensureRoot()
        var bundle = ToolTrust.systemRootsPEM()
        if !bundle.hasSuffix("\n") { bundle += "\n" }
        bundle += "\n# Burrow Local CA\n" + (try root.serializeAsPEM().pemString) + "\n"
        try Data(bundle.utf8).write(to: bundleURL, options: .atomic)
        return bundleURL
    }
}
