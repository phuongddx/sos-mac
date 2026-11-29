import Foundation
import Testing
@testable import CleanCore

/// FSEvents wrapper lifecycle and real delivery. The event-delivery test is
/// the only timing-dependent one: FSEvents coalesces with the latency we ask
/// for (0.05 s here), so a real write inside a watched temp folder must
/// arrive within a generous bound.
struct SpaceLensEventWatcherTests {

    private let fileManager = FileManager.default

    @Test func startSucceedsOnARealFolderAndStopIsIdempotent() throws {
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("lens-watch-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let watcher = SpaceLensEventWatcher(rootPath: root.path, handler: { _ in })
        #expect(watcher.start())
        #expect(watcher.start())  // idempotent
        watcher.stop()
        watcher.stop()  // idempotent
        // Restart after stop works — a rescan of the same root reuses this.
        #expect(watcher.start())
        watcher.stop()
    }

    @Test func watchedPathIsStandardized() {
        let watcher = SpaceLensEventWatcher(rootPath: "/tmp/some//folder/", handler: { _ in })
        #expect(watcher.watchedPath == "/tmp/some/folder")
        watcher.stop()
    }

    @Test func deinitStopsTheStreamWithoutCrashing() throws {
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("lens-watch-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        var watcher: SpaceLensEventWatcher? = SpaceLensEventWatcher(
            rootPath: root.path, handler: { _ in }
        )
        watcher?.start()
        watcher = nil  // deinit must invalidate the stream first
    }

    @Test func realWriteInsideTheWatchedFolderIsDelivered() async throws {
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("lens-watch-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: root) }

        let delivered = Deliveries()
        let watcher = SpaceLensEventWatcher(
            rootPath: root.path,
            latency: 0.05,
            handler: { paths in delivered.append(paths) }
        )
        guard watcher.start() else {
            Issue.record("watcher failed to start — FSEvents unavailable?")
            return
        }
        defer { watcher.stop() }

        try Data(repeating: 0x61, count: 64)
            .write(to: root.appendingPathComponent("trigger.txt"))

        // FSEvents delivers after its latency window; poll generously so a
        // busy CI machine never flakes on this.
        let deadline = Date().addingTimeInterval(8)
        var eventPaths: [String] = []
        while Date() < deadline {
            eventPaths = delivered.all
            if eventPaths.contains(where: { $0.contains("trigger.txt") }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(eventPaths.contains { $0.contains("trigger.txt") })
    }
}

/// Thread-safe collection for the watcher's queue-based callbacks.
private final class Deliveries: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ paths: [String]) {
        lock.lock()
        values.append(contentsOf: paths)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
