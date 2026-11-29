import Foundation
import Testing
@testable import CleanCore

/// A mutable holder for the stub walk's recorded calls.
private final class WalkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _roots: [String] = []
    func record(_ root: String) { lock.lock(); _roots.append(root); lock.unlock() }
    var roots: [String] { lock.lock(); defer { lock.unlock() }; return _roots }
}

struct FileIdentityValidatorTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func scanned(_ path: String) async -> ScanItem? {
        for await item in FTSWrapper.walk(root: path) where item.path == path {
            return item
        }
        return nil
    }

    /// A walk that yields exactly `entries` and reports `unreadable` paths.
    private func stubWalk(
        entries: [ScanItem],
        unreadable: [String] = [],
        recorder: WalkRecorder? = nil
    ) -> FileIdentityValidator.Walk {
        { root, onUnreadable in
            recorder?.record(root)
            return AsyncStream { continuation in
                for path in unreadable { onUnreadable(path) }
                for entry in entries { continuation.yield(entry) }
                continuation.finish()
            }
        }
    }

    private func directoryItem(device: UInt64 = 7, inode: UInt64 = 42) -> ScanItem {
        ScanItem(path: "/tmp/unit", size: 0, kind: .directory,
                 deviceID: device, inode: inode, mtimeNanoseconds: 1)
    }

    private func child(_ name: String, device: UInt64 = 7, dataless: Bool = false) -> ScanItem {
        ScanItem(path: "/tmp/unit/\(name)", size: 1, kind: .file,
                 deviceID: device, inode: 100, isDataless: dataless, mtimeNanoseconds: 1)
    }

    // MARK: - #1 identity

    @Test func unchangedFilePasses() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try "hi".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))

        #expect(FileIdentityValidator().rejectionReason(for: item) == nil)
    }

    @Test func itemWithoutIdentityIsSkipped() {
        let item = ScanItem(path: "/definitely/not/here", size: 1, kind: .file)
        #expect(FileIdentityValidator().rejectionReason(for: item) == nil)
    }

    @Test func partialIdentityIsNotTreatedAsIdentity() {
        // deviceID alone (no inode) is not enough to compare — skipped, not guessed.
        let item = ScanItem(path: "/definitely/not/here", size: 1, kind: .file, deviceID: 1)
        #expect(FileIdentityValidator().rejectionReason(for: item) == nil)
    }

    @Test func missingPathIsRejected() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try "hi".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))
        try FileManager.default.removeItem(at: file)

        #expect(FileIdentityValidator().rejectionReason(for: item) == FileIdentityValidator.changedReason)
    }

    @Test func eachIdentityFieldMismatchIsRejected() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try "hi".write(to: file, atomically: true, encoding: .utf8)
        let real = try #require(await scanned(file.path))
        let validator = FileIdentityValidator()

        func variant(device: UInt64? = nil, inode: UInt64? = nil,
                     kind: ScanItemKind? = nil, mtime: Int64? = nil) -> ScanItem {
            ScanItem(path: real.path, size: real.size, kind: kind ?? real.kind,
                     deviceID: device ?? real.deviceID, inode: inode ?? real.inode,
                     mtimeNanoseconds: mtime ?? real.mtimeNanoseconds)
        }

        #expect(validator.rejectionReason(for: variant()) == nil)
        #expect(validator.rejectionReason(for: variant(device: real.deviceID! &+ 1)) == FileIdentityValidator.changedReason)
        #expect(validator.rejectionReason(for: variant(inode: real.inode! &+ 1)) == FileIdentityValidator.changedReason)
        #expect(validator.rejectionReason(for: variant(kind: .directory)) == FileIdentityValidator.changedReason)
        #expect(validator.rejectionReason(for: variant(mtime: real.mtimeNanoseconds! + 1)) == FileIdentityValidator.changedReason)
    }

    @Test func atomicReplaceIsRejected() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try "one".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))
        try "two".write(to: file, atomically: true, encoding: .utf8)

        #expect(FileIdentityValidator().rejectionReason(for: item) == FileIdentityValidator.changedReason)
    }

    @Test func symlinkIsNotFollowed() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target.txt")
        try "t".write(to: target, atomically: true, encoding: .utf8)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let item = try #require(await scanned(link.path))

        // The scan captured the link itself (kind symlink, the link's own inode).
        #expect(item.kind == .symlink)
        #expect(FileIdentityValidator().rejectionReason(for: item) == nil)
    }

    // MARK: - #2 descendants

    @Test func cleanTreePasses() async {
        let validator = FileIdentityValidator(walk: stubWalk(entries: [
            directoryItem(), child("a"), child("b")
        ]))
        #expect(await validator.descendantRejectionReason(for: directoryItem()) == nil)
    }

    @Test func datalessDescendantRejectsTheWholeUnit() async {
        let validator = FileIdentityValidator(walk: stubWalk(entries: [
            directoryItem(), child("a"), child("cloud", dataless: true), child("b")
        ]))
        #expect(await validator.descendantRejectionReason(for: directoryItem())
                == FileIdentityValidator.datalessDescendantReason)
    }

    @Test func otherDeviceDescendantRejectsTheWholeUnit() async {
        let validator = FileIdentityValidator(walk: stubWalk(entries: [
            directoryItem(), child("a"), child("mounted", device: 99)
        ]))
        #expect(await validator.descendantRejectionReason(for: directoryItem())
                == FileIdentityValidator.otherVolumeDescendantReason)
    }

    @Test func unreadableDescendantRejectsTheWholeUnit() async {
        let validator = FileIdentityValidator(walk: stubWalk(
            entries: [directoryItem(), child("a")],
            unreadable: ["/tmp/unit/locked"]))
        #expect(await validator.descendantRejectionReason(for: directoryItem())
                == FileIdentityValidator.unreadableDescendantReason)
    }

    @Test func descendantWithoutStatDataIsTreatedAsUnreadable() async {
        let noStat = ScanItem(path: "/tmp/unit/odd", size: 0, kind: .file)
        let validator = FileIdentityValidator(walk: stubWalk(entries: [directoryItem(), noStat]))
        #expect(await validator.descendantRejectionReason(for: directoryItem())
                == FileIdentityValidator.unreadableDescendantReason)
    }

    @Test func aWalkThatYieldsNothingFailsClosed() async {
        let validator = FileIdentityValidator(walk: stubWalk(entries: []))
        #expect(await validator.descendantRejectionReason(for: directoryItem())
                == FileIdentityValidator.unreadableDescendantReason)
    }

    @Test func onlyDirectoriesWithIdentityAreWalked() async {
        let recorder = WalkRecorder()
        let validator = FileIdentityValidator(walk: stubWalk(
            entries: [child("cloud", dataless: true)], recorder: recorder))

        let file = ScanItem(path: "/tmp/f", size: 1, kind: .file, deviceID: 7, inode: 1)
        let bareDirectory = ScanItem(path: "/tmp/d", size: 1, kind: .directory)

        #expect(await validator.descendantRejectionReason(for: file) == nil)
        #expect(await validator.descendantRejectionReason(for: bareDirectory) == nil)
        #expect(recorder.roots.isEmpty)
        _ = await validator.descendantRejectionReason(for: directoryItem())
        #expect(recorder.roots == ["/tmp/unit"])
    }

    @Test func realDirectoryWalkPassesOnACleanTree() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "x".write(to: sub.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let item = try #require(await scanned(dir.path))

        #expect(await FileIdentityValidator().validate(item) == nil)
    }

    @Test func realDirectoryWithAnUnreadableSubfolderIsRejected() async throws {
        let dir = try makeTempDir()
        let locked = dir.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try "x".write(to: locked.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let item = try #require(await scanned(dir.path))
        // Make the subfolder unreadable *after* the scan captured the unit.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: dir)
        }

        // chmod on a child changes the child's ctime, not the parent's mtime, so
        // #1 passes and #2 is what catches it.
        #expect(FileIdentityValidator().rejectionReason(for: item) == nil)
        #expect(await FileIdentityValidator().descendantRejectionReason(for: item)
                == FileIdentityValidator.unreadableDescendantReason)
    }

    @Test func validateRunsIdentityBeforeTheWalk() async {
        let recorder = WalkRecorder()
        let validator = FileIdentityValidator(walk: stubWalk(entries: [], recorder: recorder))
        // A directory whose path doesn't exist: #1 rejects, the walk never runs.
        let item = ScanItem(path: "/nonexistent-\(UUID().uuidString)", size: 0, kind: .directory,
                            deviceID: 1, inode: 2, mtimeNanoseconds: 3)
        #expect(await validator.validate(item) == FileIdentityValidator.changedReason)
        #expect(recorder.roots.isEmpty)
    }
}
