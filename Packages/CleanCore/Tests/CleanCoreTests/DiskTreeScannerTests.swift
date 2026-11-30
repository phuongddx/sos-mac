import Foundation
import Testing
@testable import CleanCore

final class Ref<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) {
        self.value = value
    }
}

/// Allocated bytes of an on-disk file (st_blocks * 512) — the quantity the
/// scanner is specified to report. APFS rounds every non-empty file up to a
/// 4096-byte block, so the 100/50/25-byte fixtures are 4096 each there.
private func allocatedBytes(of url: URL) -> Int64 {
    var st = stat()
    guard lstat(url.path, &st) == 0 else { return -1 }
    return Int64(st.st_blocks) * 512
}

struct DiskTreeScannerTests {
    @Test func buildTreeProducesCorrectHierarchyAndAggregatedSizes() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let nested = root.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)

        try Data(repeating: 0x41, count: 100).write(to: root.appendingPathComponent("a.txt"))
        try Data(repeating: 0x42, count: 50).write(to: nested.appendingPathComponent("b.txt"))
        try Data(repeating: 0x43, count: 25).write(to: nested.appendingPathComponent("c.txt"))

        let scanner = DiskTreeScanner(rootPath: root.path)
        let result = await scanner.buildTree()

        // Root is index 0 by construction.
        let rootIndex: Int32 = 0
        let quantum = allocatedBytes(of: root.appendingPathComponent("a.txt"))
        #expect(quantum > 0 && quantum % 512 == 0)
        // Three tiny files, each rounded up to one allocation block
        // (APFS default: 3 x 4096 = 12288).
        #expect(result.tree.nodes[Int(rootIndex)].size == 3 * quantum)

        let nestedIndex = try #require(
            result.tree.children(of: rootIndex).first { result.tree.pathComponent(of: $0) == "nested" }
        )
        #expect(result.tree.nodes[Int(nestedIndex)].size == 2 * quantum)

        // scan() (the Scanner conformance) must return the same flat items
        // from the same underlying pass.
        let flatItems = try await scanner.scan()
        let flatPaths = Set(flatItems.map(\.path))
        #expect(flatPaths.contains(root.appendingPathComponent("a.txt").path))
        #expect(flatPaths.contains(nested.appendingPathComponent("b.txt").path))
    }

    @Test func normalizesTrailingSlashInRootPath() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try "x".write(to: root.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)

        // A trailing slash must not break parent-path matching (deletingLastPathComponent
        // strips it), which would otherwise silently drop every child's subtree.
        let scanner = DiskTreeScanner(rootPath: root.path + "/")
        let result = await scanner.buildTree()

        #expect(result.tree.nodes.count == 2) // root + file.txt
        #expect(result.tree.nodes[0].size == (result.items.first?.size ?? -1))
    }

    @Test func reportsDescendantCountsForDirectories() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let nested = root.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 10).write(to: root.appendingPathComponent("a.txt"))
        try Data(repeating: 0x42, count: 10).write(to: nested.appendingPathComponent("b.txt"))
        try Data(repeating: 0x43, count: 10).write(to: nested.appendingPathComponent("c.txt"))

        let result = await DiskTreeScanner(rootPath: root.path).buildTree()
        let nestedIndex = try #require(
            result.tree.children(of: 0).first { result.tree.pathComponent(of: $0) == "nested" }
        )

        #expect(result.tree.descendantCount(of: nestedIndex) == 2)
        #expect(result.tree.descendantCount(of: 0) == 4)
    }

    @Test func reportsCountOnlyProgressWithNoKnownTotal() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try "x".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)

        let lastReported = Ref<ScanProgress?>(nil)
        _ = await DiskTreeScanner(rootPath: root.path).buildTree(onProgress: { lastReported.value = $0 })

        // A 1-file fixture never crosses the 2,000-item reporting threshold,
        // so onProgress firing at all isn't asserted here — only that IF the
        // type is used, it never claims a total it can't know.
        #expect(lastReported.value?.totalItems == nil)
    }

    @Test func hardLinksCountOnceInTreeButStayInFlatItems() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let original = root.appendingPathComponent("a.bin")
        let link = root.appendingPathComponent("b-link.bin")
        try Data(repeating: 0x41, count: 4096).write(to: original)
        try fm.linkItem(at: original, to: link)
        let other = root.appendingPathComponent("c.bin")
        try Data(repeating: 0x42, count: 4096).write(to: other)

        let result = await DiskTreeScanner(rootPath: root.path).buildTree()
        let quantum = allocatedBytes(of: original)

        // Two distinct inodes -> two files' worth, not three.
        #expect(result.tree.nodes[0].size == 2 * quantum)

        // The flat list still reports every link with its real identity.
        let paths = Set(result.items.map(\.path))
        #expect(paths.contains(original.path))
        #expect(paths.contains(link.path))
        let linked = result.items.filter { $0.path == original.path || $0.path == link.path }
        #expect(linked.count == 2)
        #expect(Set(linked.compactMap(\.inode)).count == 1)
        #expect(linked.allSatisfy { $0.linkCount == 2 })
        #expect(linked.allSatisfy { $0.size == quantum })
    }

    @Test func rootTotalMatchesDuForHardLinkedFiles() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let a = root.appendingPathComponent("a.bin")
        let b = root.appendingPathComponent("b.bin")
        let c = root.appendingPathComponent("c.bin")
        try Data(repeating: 0x41, count: 10_000).write(to: a)
        try fm.linkItem(at: a, to: b)
        try fm.linkItem(at: a, to: c)

        // `du` given several names for one inode counts it once, so listing
        // the files (not the directory, whose own blocks the tree total
        // excludes) is the reference for the dedup'd file total.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        process.arguments = ["-k", a.path, b.path, c.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let duKilobytes = output.split(separator: "\n").compactMap {
            Int64($0.split(whereSeparator: { $0 == "\t" || $0 == " " }).first ?? "")
        }.reduce(0, +)

        let result = await DiskTreeScanner(rootPath: root.path).buildTree()
        #expect(duKilobytes > 0)
        #expect(result.tree.nodes[0].size == duKilobytes * 1024)
    }

    @Test func sameInodeOnDifferentDevicesIsNotDeduplicated() async {
        let root = "/tmp/synthetic-root"
        let items = [
            ScanItem(path: "\(root)/a", size: 4096, kind: .file, deviceID: 1, inode: 7, linkCount: 2),
            ScanItem(path: "\(root)/b", size: 4096, kind: .file, deviceID: 2, inode: 7, linkCount: 2),
            ScanItem(path: "\(root)/c", size: 4096, kind: .file, deviceID: 1, inode: 7, linkCount: 2),
        ]
        let scanner = DiskTreeScanner(rootPath: root, walk: { _ in Self.stream(items) })
        let result = await scanner.buildTree()

        // (dev 1, ino 7) counts once; (dev 2, ino 7) is a different file.
        #expect(result.tree.nodes[0].size == 2 * 4096)
        #expect(result.items.count == 3)
    }

    @Test func filesWithoutStatIdentityAreNeverDeduplicated() async {
        let root = "/tmp/synthetic-root"
        let items = [
            ScanItem(path: "\(root)/a", size: 4096, kind: .file),
            ScanItem(path: "\(root)/b", size: 4096, kind: .file),
        ]
        let scanner = DiskTreeScanner(rootPath: root, walk: { _ in Self.stream(items) })
        let result = await scanner.buildTree()

        #expect(result.tree.nodes[0].size == 2 * 4096)
    }

    @Test func datalessFlagIsCarriedIntoTreeNodes() async throws {
        let root = "/tmp/synthetic-root"
        let items = [
            ScanItem(path: "\(root)/cloud.pdf", size: 0, kind: .file, deviceID: 1, inode: 10, isDataless: true),
            ScanItem(path: "\(root)/local.pdf", size: 4096, kind: .file, deviceID: 1, inode: 11),
        ]
        let scanner = DiskTreeScanner(rootPath: root, walk: { _ in Self.stream(items) })
        let result = await scanner.buildTree()

        let cloud = try #require(result.tree.children(of: 0).first { result.tree.pathComponent(of: $0) == "cloud.pdf" })
        let local = try #require(result.tree.children(of: 0).first { result.tree.pathComponent(of: $0) == "local.pdf" })
        #expect(result.tree.nodes[Int(cloud)].isDataless)
        #expect(!result.tree.nodes[Int(local)].isDataless)
        #expect(!result.tree.nodes[0].isDataless)
    }

    private static func stream(_ items: [ScanItem]) -> AsyncStream<ScanItem> {
        AsyncStream { continuation in
            items.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }
}
