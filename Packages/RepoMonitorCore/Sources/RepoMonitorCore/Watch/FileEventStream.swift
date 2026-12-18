import CoreServices
import Foundation

/// One FSEvents stream, delivering changed directories on the main actor.
@MainActor
public final class FileEventStream {
    public struct Event: Sendable {
        public let path: String
        /// Events were dropped or coalesced; everything under `path` may have changed.
        public let mustRescan: Bool
    }

    private var stream: FSEventStreamRef?
    private var watched: [String] = []
    private let handler: @MainActor ([Event]) -> Void

    public init(handler: @escaping @MainActor ([Event]) -> Void) {
        self.handler = handler
    }

    public func watch(_ paths: [String]) {
        let unique = Array(Set(paths)).sorted()
        guard unique != watched else { return }
        stop()
        watched = unique
        guard !unique.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let names = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            let rescanMask = FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
            let events = (0..<min(count, names.count)).map { Event(path: names[$0], mustRescan: flags[$0] & rescanMask != 0) }
            let stream = Unmanaged<FileEventStream>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { stream.handler(events) }
        }
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, unique as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        ) else { return }
        FSEventStreamSetDispatchQueue(created, DispatchQueue.main)
        FSEventStreamStart(created)
        stream = created
    }

    public func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        watched = []
    }
}
