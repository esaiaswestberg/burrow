import Foundation
import Testing
@testable import BurrowCore

/// Uses a throwaway service name, so real Burrow items are never touched.
@Suite struct KeychainStoreTests {
    let store = KeychainStore(service: "io.github.esaiaswestberg.burrow.tests.\(UUID().uuidString)")

    @Test func saveReadReplaceDelete() throws {
        defer { store.deleteAll(for: "m") }
        #expect(store.read("m", .password) == nil)

        try store.save("first", for: "m", .password, label: "Burrow test")
        #expect(store.read("m", .password) == "first")
        #expect(store.contains("m", .password))

        try store.save("second", for: "m", .password, label: "Burrow test")
        #expect(store.read("m", .password) == "second")

        store.delete("m", .password)
        #expect(store.read("m", .password) == nil)
    }

    @Test func kindsAndMachinesAreSeparate() throws {
        defer {
            store.deleteAll(for: "a")
            store.deleteAll(for: "b")
        }
        try store.save("pw", for: "a", .password, label: "t")
        try store.save("pp", for: "a", .passphrase, label: "t")
        try store.save("other", for: "b", .password, label: "t")
        #expect(store.read("a", .password) == "pw")
        #expect(store.read("a", .passphrase) == "pp")
        #expect(store.read("b", .password) == "other")

        store.deleteAll(for: "a")
        #expect(store.read("a", .password) == nil && store.read("a", .passphrase) == nil)
        #expect(store.read("b", .password) == "other")
    }

    @Test func unicodeSecretsRoundTrip() throws {
        defer { store.deleteAll(for: "m") }
        try store.save("pässwörd 🔑", for: "m", .passphrase, label: "t")
        #expect(store.read("m", .passphrase) == "pässwörd 🔑")
    }
}
