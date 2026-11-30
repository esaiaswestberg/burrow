import Foundation

/// Serializes Burrow's Keychain calls. The file-based login keychain isn't
/// consistent under concurrent use within one process: creating or deleting
/// a key while a password is saved or read can make those calls see stale or
/// missing items. Burrow touches Keychain from the main thread (logins) and
/// the HTTPS proxy's threads (signing certificates), so every call goes
/// through this lock.
public enum KeychainAccess {
    private static let lock = NSRecursiveLock()

    public static func serialized<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
