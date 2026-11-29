import Foundation
import Observation
import os

private let log = Logger(subsystem: BurrowInfo.bundleIdentifier, category: "config")

/// Owns `config.yaml`: loads it, saves it atomically, and reloads it when it
/// changes on disk. An invalid file never replaces the last good config.
@MainActor @Observable
public final class ConfigStore {
    /// `$XDG_CONFIG_HOME/burrow/config.yaml`, or `~/.config/burrow/config.yaml`.
    public static func defaultFileURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let base: URL
        if let xdg = environment["XDG_CONFIG_HOME"], xdg.hasPrefix("/") {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            base = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".config", directoryHint: .isDirectory)
        }
        return base.appending(path: "burrow/config.yaml", directoryHint: .notDirectory)
    }

    public let fileURL: URL

    /// The active config: the last version that loaded without errors.
    public private(set) var config = BurrowConfig()
    /// Warnings for the active config.
    public private(set) var warnings: [ConfigIssue] = []
    /// Set when the file on disk is broken; cleared by the next good load or save.
    public private(set) var loadError: ConfigError?
    /// Bumped on every successful load or save, so observers can tell a reload happened.
    public private(set) var revision = 0

    /// Bytes last read from or written to disk; identical bytes are not reloaded,
    /// which is also how Burrow ignores change events for its own saves.
    @ObservationIgnored private var lastKnownData: Data?
    @ObservationIgnored private var watcher: FileWatcher?

    public init(fileURL: URL = ConfigStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    /// The file actually written: if config.yaml is a symlink (e.g. into a
    /// dotfiles repo), write through it instead of replacing the link.
    var resolvedFileURL: URL { fileURL.resolvingSymlinksInPath() }

    /// Loads the file, creating a starter config if none exists.
    public func load() {
        let url = resolvedFileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try write(Data(ConfigCodec.starterTemplate.utf8), to: url)
            } catch {
                fail(.io("Couldn't create \(url.path): \(error.localizedDescription)"))
                return
            }
        }
        reloadFromDisk(force: true)
    }

    /// Re-reads the file. Skips the work when the bytes haven't changed unless `force` is set.
    public func reloadFromDisk(force: Bool = false) {
        let url = resolvedFileURL
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // Mid-save by an editor, or deleted. Keep the current config.
            if FileManager.default.fileExists(atPath: url.path) {
                fail(.io("Couldn't read \(url.path): \(error.localizedDescription)"))
            }
            return
        }
        if !force, data == lastKnownData { return }
        lastKnownData = data

        do {
            let decoded = try ConfigCodec.decode(String(decoding: data, as: UTF8.self))
            let issues = ConfigValidator.validate(decoded.config)
            guard issues.errors.isEmpty else { throw ConfigError.invalid(issues.errors) }
            apply(decoded.config, warnings: issues.warnings)
            if decoded.generatedIDCount > 0 {
                // Persist the new ids so they survive the next launch.
                try save(decoded.config)
            }
        } catch let error as ConfigError {
            fail(error)
        } catch {
            fail(.io(error.localizedDescription))
        }
    }

    private func fail(_ error: ConfigError) {
        loadError = error
        log.error("Config not loaded, keeping last good config: \(error.description, privacy: .public)")
    }

    /// Validates and writes `newConfig` atomically, then makes it active.
    /// Throws without touching the file if validation finds errors.
    public func save(_ newConfig: BurrowConfig) throws(ConfigError) {
        let issues = ConfigValidator.validate(newConfig)
        guard issues.errors.isEmpty else { throw .invalid(issues.errors) }

        let data = Data(try ConfigCodec.encode(newConfig).utf8)
        let url = resolvedFileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try write(data, to: url)
        } catch {
            throw .io("Couldn't write \(url.path): \(error.localizedDescription)")
        }
        lastKnownData = data
        apply(newConfig, warnings: issues.warnings)
    }

    /// Starts reloading automatically when the file changes on disk.
    public func startWatching() {
        guard watcher == nil else { return }
        let directories = [fileURL.deletingLastPathComponent(), resolvedFileURL.deletingLastPathComponent()]
        let watcher = FileWatcher(directories: directories) { [weak self] in
            self?.reloadFromDisk()
        }
        watcher.start()
        self.watcher = watcher
    }

    public func stopWatching() {
        watcher?.stop()
        watcher = nil
    }

    private func apply(_ newConfig: BurrowConfig, warnings: [ConfigIssue]) {
        config = newConfig
        self.warnings = warnings
        loadError = nil
        revision += 1
        log.notice("""
            Config revision \(self.revision, privacy: .public): \(newConfig.machines.count, privacy: .public) machines, \
            \(newConfig.projects.count, privacy: .public) projects, \(warnings.count, privacy: .public) warnings
            """)
    }

    private func write(_ data: Data, to url: URL) throws {
        // .atomic writes a temp file and renames it over the original, so a
        // crash or a concurrent reader never sees a half-written config.
        try data.write(to: url, options: .atomic)
    }
}
