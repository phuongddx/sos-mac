import Foundation
import Testing
@testable import CleanCore

struct SizeGrouperTests {
    @Test func singletonSizeFilesAreExcludedFromGroups() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Sizes are allocated bytes (st_blocks * 512), so buckets are block
        // quanta: two 100-byte files share one bucket (a block each; APFS:
        // 4096), while a 3-block file is alone in its own bucket and must
        // never appear in any group.
        var st = stat()
        try Data(repeating: 0x41, count: 100).write(to: root.appendingPathComponent("a.bin"))
        #expect(lstat(root.appendingPathComponent("a.bin").path, &st) == 0)
        let quantum = Int64(st.st_blocks) * 512
        try Data(repeating: 0x42, count: 100).write(to: root.appendingPathComponent("b.bin"))
        try Data(repeating: 0x43, count: Int(quantum) * 2 + 1).write(to: root.appendingPathComponent("unique.bin"))
        #expect(lstat(root.appendingPathComponent("unique.bin").path, &st) == 0)
        let uniqueAllocated = Int64(st.st_blocks) * 512

        let groups = await SizeGrouper().group(rootPath: root.path)

        #expect(uniqueAllocated != quantum)
        #expect(groups[uniqueAllocated] == nil)
        let sharedGroup = try #require(groups[quantum])
        #expect(Set(sharedGroup.map(\.path)) == Set([
            root.appendingPathComponent("a.bin").path,
            root.appendingPathComponent("b.bin").path
        ]))
    }

    @Test func emptyDirectoryProducesNoGroups() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let groups = await SizeGrouper().group(rootPath: root.path)
        #expect(groups.isEmpty)
    }

    @Test func zeroByteFilesAreExcludedEvenWhenThereAreSeveral() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // Several empty files (like .gitkeep placeholders) all share size 0
        // and would otherwise form one giant meaningless "duplicate group."
        try Data().write(to: root.appendingPathComponent("a.keep"))
        try Data().write(to: root.appendingPathComponent("b.keep"))
        try Data().write(to: root.appendingPathComponent("c.keep"))

        let groups = await SizeGrouper().group(rootPath: root.path)
        #expect(groups[0] == nil)
        #expect(groups.isEmpty)
    }
}
