import CoreServices
import Foundation

/// Watches one scan root with FSEvents and delivers coalesced change-path
/// batches to the Space Lens live-update pipeline (spec §"Track C — full
/// #7 variant").
///
/// FSEvents is asked for per-file events (`kFSEventStreamCreateFlagFileEvents`)
/// with a latency window — the system coalesces bursts itself, and the
/// callback then hands the whole batch to `handler` as plain paths. Time-
/// based debouncing needs no second layer here.
///
/// Concurrency: `@unchecked Sendable` is justified because every piece of
/// mutable state (`stream`) is only touched on the private serial queue the
/// stream is scheduled on; `start`/`stop` synchronize onto it. The C callback
/// receives the watcher through an *unretained* context pointer, so
/// `deinit` invalidates the stream before the object goes away — a callback
/// can never run against freed memory. The handler is called on that same
/// serial queue; callers hop to their own actor (the view model hops to the
/// main actor).
///
/// Fail closed: if the stream cannot be created or started, `start()`
/// returns `false` and the map simply keeps its existing staleness badge —
/// no watching is better than silently pretending to watch. In the MAS
/// sandbox the caller only starts a watcher for a path whose security-
/// scoped bookmark is held; FSEvents without a held scope reports nothing.
public final class SpaceLensEventWatcher: @unchecked Sendable {

    /// FSEvents' own coalescing window, in seconds. 0.5 s keeps a burst of
    /// writes (a build, a checkout, a copy) to one callback while still
    /// feeling live to a person watching the map.
    public static let defaultLatency: TimeInterval = 0.5

    private let rootPath: String
    private let latency: TimeInterval
    private let handler: @Sendable ([String]) -> Void

    /// The serial queue the stream is scheduled on — also the only queue
    /// that touches `stream`.
    private let streamQueue = DispatchQueue(
        label: "com.nextlabs.sosmac.cleancore.space-lens.fsevents", qos: .utility
    )
    /// Tag used to recognize "already on streamQueue" so `stop()` can never
    /// deadlock against its own queue (e.g. a handler that releases the last
    /// reference synchronously). A full-range random value: unique per
    /// instance, and no arithmetic that could trap.
    private static let queueKey = DispatchSpecificKey<UInt>()
    private let queueTag: UInt = UInt.random(in: .min ... .max)

    private var stream: FSEventStreamRef?

    public init(
        rootPath: String,
        latency: TimeInterval = SpaceLensEventWatcher.defaultLatency,
        handler: @escaping @Sendable ([String]) -> Void
    ) {
        self.rootPath = (rootPath as NSString).standardizingPath
        self.latency = max(latency, 0)
        self.handler = handler
        streamQueue.setSpecific(key: Self.queueKey, value: queueTag)
    }

    deinit {
        // No retain exists on streamQueue (the C callback holds this watcher
        // unretained), so deinit never runs there — but the guarded stop
        // keeps that true by construction, not by hope.
        stopLockedIfOnQueueOtherwiseSync()
    }

    /// Creates and starts the stream. `false` — without side effects — when
    /// the stream cannot be created or started (fail closed). Idempotent:
    /// a second `start()` while running just returns `true`.
    @discardableResult
    public func start() -> Bool {
        var started = false
        streamQueue.sync {
            guard stream == nil else {
                started = true
                return
            }
            started = createAndStartStreamLocked()
        }
        return started
    }

    /// Stops and releases the stream. Idempotent; safe from any thread and
    /// from the stream's own queue.
    public func stop() {
        stopLockedIfOnQueueOtherwiseSync()
    }

    /// The path being watched (standardized).
    public var watchedPath: String { rootPath }

    // MARK: - Stream lifecycle (streamQueue only)

    private func createAndStartStreamLocked() -> Bool {
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            Self.eventCallback,
            &context,
            [rootPath as CFString] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents)
        ) else {
            return false
        }

        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, streamQueue)
        guard FSEventStreamStart(stream) else {
            stopStreamLocked()
            return false
        }
        return true
    }

    private func stopStreamLocked() {
        guard let stream else { return }
        self.stream = nil
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private func stopLockedIfOnQueueOtherwiseSync() {
        if DispatchQueue.getSpecific(key: Self.queueKey) == queueTag {
            stopStreamLocked()
        } else {
            streamQueue.sync { self.stopStreamLocked() }
        }
    }

    // MARK: - Event delivery (streamQueue only)

    /// The C callback bridge: converts the raw `char **` path array into
    /// `[String]` and hands the whole coalesced batch to the handler.
    private func deliver(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        handler(paths)
    }

    /// A plain C function pointer cannot capture context, so the watcher
    /// travels through `FSEventStreamContext.info` as an unretained pointer
    /// (invalidation always precedes deinit — see `stop()`).
    private static let eventCallback: FSEventStreamCallback = { _, context, count, paths, _, _ in
        guard let context else { return }
        let watcher = Unmanaged<SpaceLensEventWatcher>.fromOpaque(context).takeUnretainedValue()

        var collected: [String] = []
        collected.reserveCapacity(count)
        // Without kFSEventStreamCreateFlagUseCFTypes the paths arrive as C
        // strings — bind once, then read each entry.
        let cPaths = paths.assumingMemoryBound(to: UnsafeMutablePointer<CChar>?.self)
        for index in 0..<count {
            if let cPath = cPaths[index] {
                collected.append(String(cString: cPath))
            }
        }
        watcher.deliver(collected)
    }
}
