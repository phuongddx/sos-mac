import Foundation
import Testing
@testable import CleanCore

/// End-to-end partial rescan over real temp trees: the updater coalesces
/// event paths, re-walks only the changed subtrees, and rebuilds the merged
/// map through the same tree builder a full scan uses. The mount-boundary
/// device filter is exercised with an injected device reader (a real mount
/// cannot be created in CI).
struct SpaceLensLiveUpdaterTests {

    private let fileManager = FileManager.default

    private func standardPath(_ url: URL) -> String {
        (url.path as NSString).standardizingPath
    }

    private func makeTree() throws -> URL {
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("lens-live-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        let nested = root.appendingPathComponent("Nested", isDirectory: true)
        try fileManager.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: 4096).write(to: nested.appendingPathComponent("b.dat"))
        try Data(repeating: 0x61, count: 4096).write(to: root.appendingPathComponent("a.dat"))
        return root
    }

    /// A real snapshot: full scan + root device, exactly what the view model
    /// captures when a scan completes.
    private func snapshot(root: URL) async -> SpaceLensLiveUpdater.Snapshot {
        let rootPath = standardPath(root)
        let scan = await DiskTreeScanner(rootPath: rootPath).buildTree()
        return SpaceLensLiveUpdater.Snapshot(
            rootPath: rootPath,
            rootDeviceID: SpaceLensLiveUpdater.lstatDeviceID(rootPath),
            items: scan.items,
            knownDirectoryPaths: Set(scan.directoryIndexByPath.keys)
        )
    }

    @Test func newFileAppearsAndRootTotalGrows() async throws {
        let root = try makeTree()
        defer { try? fileManager.removeItem(at: root) }
        let before = await snapshot(root: root)
        let beforeTotal = before.items.reduce(0) { $0 + $1.size }

        try Data(repeating: 0x62, count: 8192)
            .write(to: root.appendingPathComponent("Nested").appendingPathComponent("new.dat"))

        let applied = try #require(await SpaceLensLiveUpdater().update(
            snapshot: before,
            changedPaths: ["\(standardPath(root))/Nested/new.dat"]
        ))

        let paths = Set(applied.items.map(\.path))
        #expect(paths.contains("\(standardPath(root))/Nested/new.dat"))
        let afterTotal = applied.items.reduce(0) { $0 + $1.size }
        #expect(afterTotal == beforeTotal + 8192)
        // The rebuilt root node carries the new total.
        #expect(applied.tree.nodes[0].size == afterTotal)
        // The changed subtree is reported.
        #expect(applied.changedSubtreeRoots == ["\(standardPath(root))/Nested"])
    }

    @Test func deletedSubtreeVanishesFromTheMap() async throws {
        let root = try makeTree()
        defer { try? fileManager.removeItem(at: root) }
        let before = await snapshot(root: root)
        let nestedPath = "\(standardPath(root))/Nested"

        try fileManager.removeItem(at: root.appendingPathComponent("Nested"))

        let applied = try #require(await SpaceLensLiveUpdater().update(
            snapshot: before,
            changedPaths: [nestedPath]
        ))

        let paths = Set(applied.items.map(\.path))
        #expect(!paths.contains { $0.hasPrefix(nestedPath) })
        // The walk of the gone root returned nothing → the subtree is gone.
        #expect(applied.changedSubtreeRoots == [nestedPath])
    }

    @Test func onlyTheChangedSubtreeIsRewalked() async throws {
        let root = try makeTree()
        defer { try? fileManager.removeItem(at: root) }
        let before = await snapshot(root: root)

        // Change b.dat's content in place (same size, new mtime identity).
        try Data(repeating: 0x63, count: 4096)
            .write(to: root.appendingPathComponent("Nested").appendingPathComponent("b.dat"))

        let applied = try #require(await SpaceLensLiveUpdater().update(
            snapshot: before,
            changedPaths: ["\(standardPath(root))/Nested/b.dat"]
        ))

        // The item's identity was refreshed (mtime captured again).
        let refreshed = applied.items.first { $0.path == "\(standardPath(root))/Nested/b.dat" }
        let old = before.items.first { $0.path == "\(standardPath(root))/Nested/b.dat" }
        #expect(refreshed?.mtimeNanoseconds != old?.mtimeNanoseconds)
        // The untouched sibling kept its exact scanned identity.
        let untouched = applied.items.first { $0.path == "\(standardPath(root))/a.dat" }
        let untouchedBefore = before.items.first { $0.path == "\(standardPath(root))/a.dat" }
        #expect(untouched?.mtimeNanoseconds == untouchedBefore?.mtimeNanoseconds)
    }

    @Test func scanRootEventReplacesEverythingLikeAFullRescan() async throws {
        let root = try makeTree()
        defer { try? fileManager.removeItem(at: root) }
        let before = await snapshot(root: root)

        try Data(repeating: 0x64, count: 4096).write(to: root.appendingPathComponent("late.dat"))

        let applied = try #require(await SpaceLensLiveUpdater().update(
            snapshot: before,
            changedPaths: [standardPath(root)]
        ))

        // A fresh full scan of the same tree produces the same item set.
        let fresh = try await DiskTreeScanner(rootPath: standardPath(root)).scan()
        #expect(Set(applied.items.map(\.path)) == Set(fresh.map(\.path)))
    }

    @Test func unknownRootDeviceFailsClosedWithNoUpdate() async throws {
        let root = try makeTree()
        defer { try? fileManager.removeItem(at: root) }
        var before = await snapshot(root: root)
        before = SpaceLensLiveUpdater.Snapshot(
            rootPath: before.rootPath,
            rootDeviceID: nil,
            items: before.items,
            knownDirectoryPaths: before.knownDirectoryPaths
        )

        let applied: SpaceLensLiveUpdater.Update? = await SpaceLensLiveUpdater().update(
            snapshot: before,
            changedPaths: ["\(before.rootPath)/Nested"]
        )
        #expect(applied == nil)
    }

    @Test func subtreeOnAnotherDeviceIsSkipped() async throws {
        let root = try makeTree()
        defer { try? fileManager.removeItem(at: root) }
        let before = await snapshot(root: root)
        let realDevice = before.rootDeviceID ?? 0
        let nestedPath = "\(before.rootPath)/Nested"

        // The nested subtree reports a foreign device: the update must skip
        // it entirely (mount boundary — the full scan's FTS_XDEV walk never
        // covered that volume).
        let updater = SpaceLensLiveUpdater(
            walk: { FTSWrapper.walk(root: $0) },
            deviceOf: { path in path == nestedPath ? realDevice + 999 : realDevice }
        )
        let applied: SpaceLensLiveUpdater.Update? = await updater.update(
            snapshot: before, changedPaths: [nestedPath]
        )
        #expect(applied == nil)
    }

    @Test func unlstatableSubtreeRootIsRemovedLikeAFullRescanWould() async throws {
        let root = try makeTree()
        defer { try? fileManager.removeItem(at: root) }
        let before = await snapshot(root: root)
        let nestedPath = "\(before.rootPath)/Nested"

        // The subtree is really gone, and its root lstats to nothing: the
        // partial walk returns nothing, so the merged map drops the subtree
        // — the same truth a fresh full scan of an unreadable parent would
        // tell. (The nil device must keep the root in the rescan set.)
        try fileManager.removeItem(at: root.appendingPathComponent("Nested"))
        let updater = SpaceLensLiveUpdater(
            walk: { FTSWrapper.walk(root: $0) },
            deviceOf: { path in path == nestedPath ? nil : before.rootDeviceID }
        )
        let applied = try #require(await updater.update(
            snapshot: before, changedPaths: [nestedPath]
        ))
        #expect(!applied.items.map(\.path).contains { $0.hasPrefix(nestedPath) })
    }

    @Test func irrelevantPathsProduceNoUpdate() async throws {
        let root = try makeTree()
        defer { try? fileManager.removeItem(at: root) }
        let before = await snapshot(root: root)

        // Paths outside the scan root are dropped by the coalescer.
        let applied: SpaceLensLiveUpdater.Update? = await SpaceLensLiveUpdater().update(
            snapshot: before,
            changedPaths: ["/Users/elsewhere/x.txt"]
        )
        #expect(applied == nil)
    }
}
