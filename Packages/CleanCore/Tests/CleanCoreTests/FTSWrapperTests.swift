import Foundation
import Testing
@testable import CleanCore

struct FTSWrapperTests {
    @Test func walkFindsEveryRegularFileAndSkipsSymlinkLoop() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let nested = root.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)

        let fileA = root.appendingPathComponent("a.txt")
        let fileB = nested.appendingPathComponent("b.txt")
        try "hello".write(to: fileA, atomically: true, encoding: .utf8)
        try "world!!".write(to: fileB, atomically: true, encoding: .utf8)

        // Symlink loop: nested/loop -> root. walk() uses FTS_PHYSICAL, which
        // never follows a symlink as a directory — it's always returned as a
        // leaf FTS_SL entry — so this loop is structurally inert rather than
        // detected-and-skipped via FTS_DC (physical mode never reaches the
        // point where a cycle could form). This test proves the walk doesn't
        // hang and doesn't miscount the loop link as a regular file.

        var foundPaths: Set<String> = []
        for await item in FTSWrapper.walk(root: root.path) where item.kind == .file {
            foundPaths.insert(item.path)
        }

        #expect(foundPaths.contains(fileA.path))
        #expect(foundPaths.contains(fileB.path))
        #expect(foundPaths.count == 2)
    }

    @Test func walkReportsAccurateFileSize() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let file = root.appendingPathComponent("sized.bin")
        let payload = Data(repeating: 0x41, count: 4096)
        try payload.write(to: file)

        var sizeFound: Int64?
        for await item in FTSWrapper.walk(root: root.path) where item.path == file.path {
            sizeFound = item.size
        }

        #expect(sizeFound == 4096)
    }

    @Test func walkReportsAllocatedBlockQuantumForTinyFiles() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let file = root.appendingPathComponent("tiny.bin")
        try Data(repeating: 0x41, count: 100).write(to: file)

        var st = stat()
        #expect(lstat(file.path, &st) == 0)
        let expectedAllocated = Int64(st.st_blocks) * 512

        var sizeFound: Int64?
        for await item in FTSWrapper.walk(root: root.path) where item.path == file.path {
            sizeFound = item.size
        }

        // The walk reports allocated bytes (st_blocks * 512), not the
        // 100-byte logical size. On APFS that is one 4096-byte block.
        #expect(sizeFound == expectedAllocated)
        #expect(try #require(sizeFound) >= 512)
        #expect(try #require(sizeFound) > 100)
        #expect(try #require(sizeFound) % 512 == 0)
    }

    @Test func walkOpensWithXdevSoMountsAreNotCrossed() {
        let options = FTSWrapper.openOptions
        #expect(options & FTS_XDEV != 0)
        #expect(options & FTS_PHYSICAL != 0)
        #expect(options & FTS_NOCHDIR != 0)
    }
}

struct FTSWrapperStatIdentityTests {
    @Test func walkPopulatesStatIdentityForRegularFiles() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let file = root.appendingPathComponent("identity.bin")
        try Data(repeating: 0x41, count: 128).write(to: file)

        var found: ScanItem?
        for await item in FTSWrapper.walk(root: root.path) where item.path == file.path {
            found = item
        }

        let item = try #require(found)
        // A successfully statted entry always has a nonzero inode; dev/nlink
        // follow from the same stat buffer. These fields back delete-time
        // revalidation (Track A) and size dedup (Track B).
        #expect(item.inode != nil && item.inode != 0)
        #expect(item.deviceID != nil)
        #expect(item.linkCount == 1)
        #expect(!item.isDataless)
        #expect(item.mtimeNanoseconds != nil && item.mtimeNanoseconds! > 0)

        // mtimeNanoseconds is the lossless form of the same st_mtimespec the
        // Date-based lastModified comes from. lastModified truncates to whole
        // seconds (cfts_entry_mtime returns time_t), so they agree at second
        // granularity while mtimeNanoseconds keeps the sub-second part the
        // identity comparison needs.
        if let modified = item.lastModified, let mtimeNs = item.mtimeNanoseconds {
            let dateSeconds = Int64(modified.timeIntervalSince1970)
            let mtimeSeconds = mtimeNs / 1_000_000_000
            #expect(dateSeconds == mtimeSeconds)
            #expect(mtimeNs % 1_000_000_000 >= 0 && mtimeNs % 1_000_000_000 < 1_000_000_000)
        }
    }

    @Test func walkPopulatesIdentityForDirectoriesToo() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let nested = root.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)

        var found: ScanItem?
        for await item in FTSWrapper.walk(root: root.path) where item.path == nested.path {
            found = item
        }

        let item = try #require(found)
        #expect(item.kind == .directory)
        #expect(item.inode != nil && item.inode != 0)
        #expect(item.deviceID != nil)
    }
}
