import Foundation
import Testing
@testable import BurrowCore

@Suite struct FirefoxTrustTests {
    @Test func readsEachProfilesSetting() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "burrow-firefox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let elsewhere = base.appending(path: "elsewhere")
        for folder in ["Profiles/a.default", "Profiles/b.work", "Profiles/c.dev"] {
            try FileManager.default.createDirectory(at: base.appending(path: folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try """
            [General]
            StartWithLastProfile=1

            [Profile0]
            Name=default
            IsRelative=1
            Path=Profiles/a.default

            [Profile1]
            Name=work
            IsRelative=1
            Path=Profiles/b.work

            [Profile2]
            Name=dev
            IsRelative=1
            Path=Profiles/c.dev

            [Profile3]
            Name=external
            IsRelative=0
            Path=\(elsewhere.path)

            [Install4F96D1932A9F858E]
            Default=Profiles/a.default
            """.write(to: base.appending(path: "profiles.ini"), atomically: true, encoding: .utf8)
        try #"user_pref("security.enterprise_roots.enabled", true);"#
            .write(to: base.appending(path: "Profiles/a.default/prefs.js"), atomically: true, encoding: .utf8)
        try #"user_pref("security.enterprise_roots.enabled", false);"#
            .write(to: base.appending(path: "Profiles/b.work/prefs.js"), atomically: true, encoding: .utf8)
        // user.js wins over prefs.js.
        try #"user_pref("security.enterprise_roots.enabled", false);"#
            .write(to: base.appending(path: "Profiles/c.dev/prefs.js"), atomically: true, encoding: .utf8)
        try #"user_pref("security.enterprise_roots.enabled", true);"#
            .write(to: base.appending(path: "Profiles/c.dev/user.js"), atomically: true, encoding: .utf8)

        #expect(FirefoxTrust.profiles(in: base) == [
            .init(name: "default", usesSystemRoots: true),
            .init(name: "work", usesSystemRoots: false),
            .init(name: "dev", usesSystemRoots: true),
            .init(name: "external", usesSystemRoots: nil),
        ])
    }

    @Test func findsFirefoxBasedBrowsers() throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "burrow-support-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        for folder in ["zen", "Floorp"] {
            let base = support.appending(path: folder)
            try FileManager.default.createDirectory(at: base.appending(path: "Profiles/x"), withIntermediateDirectories: true)
            try "[Profile0]\nName=Default\nIsRelative=1\nPath=Profiles/x\n"
                .write(to: base.appending(path: "profiles.ini"), atomically: true, encoding: .utf8)
        }
        let browsers = FirefoxTrust.installedBrowsers(in: support)
        #expect(browsers.map(\.name) == ["Zen", "Floorp"])
        #expect(browsers.first?.profiles == [.init(name: "Default", usesSystemRoots: nil)])
        #expect(FirefoxTrust.names(browsers) == "Zen and Floorp")
        #expect(FirefoxTrust.names(Array(browsers.prefix(1))) == "Zen")
        let three = [FirefoxTrust.Browser(name: "Firefox", profiles: [])] + browsers
        #expect(FirefoxTrust.names(three) == "Firefox, Zen and Floorp")
    }

    @Test func noFirefoxMeansNoProfiles() {
        #expect(FirefoxTrust.profiles(in: URL(fileURLWithPath: "/nonexistent/firefox")).isEmpty)
    }
}
