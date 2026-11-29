import Foundation
import Testing
@testable import CleanCore

/// The shared tree-construction path: a full scan (DiskTreeScanner) and a
/// partial-rescan rebuild (SpaceLensTreeBuilder) must produce the same tree
/// from the same items — that parity is what lets a live update swap the
/// map without a full rescan.
struct SpaceLensTreeBuilderTests {

    /// Builds a temp tree and returns the scanner's full result, flattened.
    private func scanFixture() async throws -> (
        rootPath: String, tree: ArenaTree, items: [ScanItem], directoryIndexByPath: [String: Int32]
    ) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let nested = root.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 100).write(to: root.appendingPathComponent("a.txt"))
        try Data(repeating: 0x42, count: 50).write(to: nested.appendingPathComponent("b.txt"))
        try Data(repeating: 0x43, count: 25).write(to: nested.appendingPathComponent("c.txt"))

        let scan = await DiskTreeScanner(rootPath: root.path).buildTree()
        return (standardized(root.path), scan.tree, scan.items, scan.directoryIndexByPath)
    }

    private func standardized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    @Test func builderReproducesTheScannerTreeExactly() async throws {
        let scan = try await scanFixture()
        let rootPath = scan.directoryIndexByPath.first { $0.value == 0 }?.key ?? scan.rootPath

        let rebuilt = SpaceLensTreeBuilder().build(rootPath: rootPath, items: scan.items)

        #expect(rebuilt.tree.nodes.count == scan.tree.nodes.count)
        for (index, node) in scan.tree.nodes.enumerated() {
            #expect(rebuilt.tree.nodes[index].size == node.size)
            #expect(rebuilt.tree.nodes[index].kind == node.kind)
            #expect(rebuilt.tree.nodes[index].parentIndex == node.parentIndex)
        }
        #expect(rebuilt.directoryIndexByPath == scan.directoryIndexByPath)
    }

    @Test func directoryMapCoversRootAndEveryDirectory() async throws {
        let scan = try await scanFixture()
        let rootPath = scan.rootPath

        #expect(scan.directoryIndexByPath[rootPath] == 0)
        #expect(scan.directoryIndexByPath["\(rootPath)/nested"] != nil)
        // Files are not in the map — only directories.
        #expect(scan.directoryIndexByPath["\(rootPath)/a.txt"] == nil)
    }

    @Test func hardLinksDedupAcrossTheWholeMergedList() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let original = root.appendingPathComponent("a.bin")
        let link = root.appendingPathComponent("b-link.bin")
        try Data(repeating: 0x41, count: 4096).write(to: original)
        try fm.linkItem(at: original, to: link)

        let scan = await DiskTreeScanner(rootPath: root.path).buildTree()
        // Rebuild the tree from the same (scrambled) items: dedup is scan-wide
        // and order-independent in total.
        let rebuilt = SpaceLensTreeBuilder().build(
            rootPath: standardized(root.path),
            items: scan.items.reversed()
        )
        #expect(rebuilt.tree.nodes[0].size == scan.tree.nodes[0].size)
        #expect(rebuilt.tree.nodes.count == scan.tree.nodes.count)
    }

    @Test func itemsWithoutAKnownParentAreSkipped() {
        let built = SpaceLensTreeBuilder().build(
            rootPath: "/Users/ana/Scan",
            items: [
                ScanItem(path: "/Users/ana/Scan/orphan.txt", size: 4096, kind: .file),
            ]
        )
        // Root + nothing: the orphan's parent (the root) exists, so it lands.
        // A true orphan has no parent node to attach to:
        let built2 = SpaceLensTreeBuilder().build(
            rootPath: "/Users/ana/Scan",
            items: [
                ScanItem(path: "/Users/ana/Scan/Nested/leaf.txt", size: 4096, kind: .file),
            ]
        )
        #expect(built.tree.nodes.count == 2)
        #expect(built2.tree.nodes.count == 1)
    }
}
