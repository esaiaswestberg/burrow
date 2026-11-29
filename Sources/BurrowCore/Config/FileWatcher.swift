import CoreServices
import Foundation

/// Calls a handler on the main queue when anything changes in the watched
/// directories. Uses FSEvents so it sees every way a file gets saved:
/// atomic rename (vim, Burrow itself), in-place writes (VS Code), deletes.
@MainActor
final class FileWatcher {
    private nonisolated(unsafe) var stream: FSEventStreamRef?
    private let directories: [String]
    private let latency: TimeInterval
    private let handler: @MainActor () -> Void

    init(directories: [URL], latency: TimeInterval = 0.2, handler: @escaping @MainActor () -> Void) {
        self.directories = Array(Set(directories.map(\.path)))
        self.latency = latency
        self.handler = handler
    }

    func start() {
        guard stream == nil else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            // The stream is scheduled on the main queue.
            MainActor.assumeIsolated { watcher.handler() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, directories as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags
        ) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit {
        // `info` points at self unretained, so the stream must not outlive us.
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
