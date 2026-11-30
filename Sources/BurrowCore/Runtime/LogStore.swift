import Foundation
import Observation
import os

/// In-memory log of Burrow events and ssh output, for the Logs view.
/// Everything is mirrored to the unified log (subsystem = bundle id).
@MainActor @Observable
public final class LogStore {
    public struct Entry: Identifiable, Hashable, Sendable {
        public enum Level: Sendable { case info, warning, error }

        public let id: Int
        public let date: Date
        public let level: Level
        /// The machine this came from, or nil for Burrow itself.
        public let machineID: EntityID?
        public let message: String
    }

    public private(set) var entries: [Entry] = []
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private let limit: Int
    @ObservationIgnored private let logger = Logger(subsystem: BurrowInfo.bundleIdentifier, category: "tunnels")

    public init(limit: Int = 2000) {
        self.limit = limit
    }

    public func add(_ level: Entry.Level, _ message: String, machine: EntityID? = nil) {
        entries.append(Entry(id: nextID, date: Date(), level: level, machineID: machine, message: message))
        nextID += 1
        if entries.count > limit {
            entries.removeFirst(entries.count - limit)
        }
        let prefix = machine.map { "[\($0)] " } ?? ""
        switch level {
        case .info: logger.notice("\(prefix, privacy: .public)\(message, privacy: .public)")
        case .warning: logger.warning("\(prefix, privacy: .public)\(message, privacy: .public)")
        case .error: logger.error("\(prefix, privacy: .public)\(message, privacy: .public)")
        }
    }
}
