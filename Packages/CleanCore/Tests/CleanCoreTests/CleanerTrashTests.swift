import Foundation
import Testing
@testable import CleanCore

private struct TestCleaner: Cleaner {}

struct CleanerTrashTests {
    @Test func defaultCleanRoutesThroughTrashNotHardDelete() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        // Name embeds a UUID so the resulting Trash path is deterministic:
        // Finder/FileManager append a " 2" suffix on a name collision, which
        // would make a fixed "~/.Trash/<name>" existence check flaky against
        // leftovers from prior runs. Listing ~/.Trash's contents to search
        // for the file instead hits a TCC permission wall outside a signed,
        // user-consented app context, so a collision-proof deterministic path
        // is the robust way to prove trash-routing here.
        let uniqueName = "delete-me-\(UUID().uuidString).txt"
        let file = dir.appendingPathComponent(uniqueName)
        try "temp".write(to: file, atomically: true, encoding: .utf8)

        let item = ScanItem(path: file.path, size: 4, kind: .file)
        let result = try await TestCleaner().clean([item])

        #expect(result.succeeded.count == 1)
        #expect(result.failed.isEmpty)
        #expect(!fm.fileExists(atPath: file.path))

        let trashURL = try fm.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
        let landedPath = trashURL.appendingPathComponent(uniqueName).path
        #expect(fm.fileExists(atPath: landedPath))

        try? fm.removeItem(atPath: landedPath) // don't leave test debris in the user's real Trash
    }

    @Test func defaultCleanCollectsFailureWithoutAbortingBatch() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let goodFile = dir.appendingPathComponent("good.txt")
        try "ok".write(to: goodFile, atomically: true, encoding: .utf8)
        let missingFile = dir.appendingPathComponent("does-not-exist.txt")

        let items = [
            ScanItem(path: missingFile.path, size: 0, kind: .file),
            ScanItem(path: goodFile.path, size: 2, kind: .file)
        ]

        let result = try await TestCleaner().clean(items)

        #expect(result.succeeded.count == 1)
        #expect(result.succeeded.first?.path == goodFile.path)
        #expect(result.failed.count == 1)
        #expect(result.failed.first?.item.path == missingFile.path)
        #expect(!fm.fileExists(atPath: goodFile.path))
    }

    // MARK: - Fingerprint revalidation (#1) and audit (#3)

    /// Captures identity the way the scan does: through the real FTS walker.
    private func scanned(_ path: String) async -> ScanItem? {
        for await item in FTSWrapper.walk(root: path) where item.path == path {
            return item
        }
        return nil
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func removeFromTrash(named name: String) {
        if let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: false) {
            try? FileManager.default.removeItem(at: trash.appendingPathComponent(name))
        }
    }

    @Test func itemWithIdentityAndUnchangedFileIsStillTrashed() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "unchanged-\(UUID().uuidString).txt"
        let file = dir.appendingPathComponent(name)
        try "temp".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))
        #expect(item.inode != nil && item.deviceID != nil && item.mtimeNanoseconds != nil)

        let result = try await TestCleaner().clean([item])

        #expect(result.succeeded.count == 1)
        #expect(result.failed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        removeFromTrash(named: name)
    }

    @Test func fileRewrittenAfterCaptureIsRejectedAndLeftInPlace() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("rewritten-\(UUID().uuidString).txt")
        try "before".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))

        // An atomic rewrite swaps in a new inode (and a new mtime).
        try "after, different content".write(to: file, atomically: true, encoding: .utf8)

        let result = try await TestCleaner().clean([item])

        #expect(result.succeeded.isEmpty)
        #expect(result.failed.count == 1)
        #expect(result.failed.first?.reason == FileIdentityValidator.changedReason)
        #expect(try String(contentsOf: file, encoding: .utf8) == "after, different content")
    }

    @Test func inPlaceRewriteWithNewMtimeIsRejected() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("inplace-\(UUID().uuidString).txt")
        try "before".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))

        // Same inode, new content and mtime (no atomic swap).
        try await Task.sleep(for: .milliseconds(20))
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()

        let result = try await TestCleaner().clean([item])

        #expect(result.succeeded.isEmpty)
        #expect(result.failed.first?.reason == FileIdentityValidator.changedReason)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func fileDeletedAfterCaptureIsRejectedWithAReason() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("gone-\(UUID().uuidString).txt")
        try "temp".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))
        try FileManager.default.removeItem(at: file)

        let result = try await TestCleaner().clean([item])

        #expect(result.succeeded.isEmpty)
        #expect(result.failed.count == 1)
        #expect(result.failed.first?.reason == FileIdentityValidator.changedReason)
    }

    @Test func swappedForASymlinkIsRejected() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target.txt")
        try "keep me".write(to: target, atomically: true, encoding: .utf8)
        let file = dir.appendingPathComponent("swap-\(UUID().uuidString).txt")
        try "original".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))

        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)

        let result = try await TestCleaner().clean([item])

        #expect(result.succeeded.isEmpty)
        #expect(result.failed.first?.reason == FileIdentityValidator.changedReason)
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test func itemWithoutIdentityKeepsTheOldBehavior() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "no-identity-\(UUID().uuidString).txt"
        let file = dir.appendingPathComponent(name)
        try "temp".write(to: file, atomically: true, encoding: .utf8)
        // Rewritten after "capture" — but the item never carried identity, so
        // nothing is revalidated (non-FTS scanners opt out).
        let item = ScanItem(path: file.path, size: 4, kind: .file)
        try "changed".write(to: file, atomically: true, encoding: .utf8)

        let result = try await TestCleaner().clean([item])

        #expect(result.succeeded.count == 1)
        #expect(result.failed.isEmpty)
        removeFromTrash(named: name)
    }

    @Test func rejectionDoesNotAbortTheRestOfTheBatch() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let changedFile = dir.appendingPathComponent("changed-\(UUID().uuidString).txt")
        let goodName = "good-\(UUID().uuidString).txt"
        let goodFile = dir.appendingPathComponent(goodName)
        try "a".write(to: changedFile, atomically: true, encoding: .utf8)
        try "b".write(to: goodFile, atomically: true, encoding: .utf8)
        let changedItem = try #require(await scanned(changedFile.path))
        let goodItem = try #require(await scanned(goodFile.path))
        try "different".write(to: changedFile, atomically: true, encoding: .utf8)

        let result = try await TestCleaner().clean([changedItem, goodItem])

        #expect(result.failed.map(\.item.path) == [changedFile.path])
        #expect(result.succeeded.map(\.path) == [goodFile.path])
        removeFromTrash(named: goodName)
    }

    @Test func everyAttemptIsAuditedIncludingRejections() async throws {
        let dir = try makeTempDir()
        let logDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: logDir)
        }
        let okName = "audit-ok-\(UUID().uuidString).txt"
        let okFile = dir.appendingPathComponent(okName)
        let badFile = dir.appendingPathComponent("audit-bad-\(UUID().uuidString).txt")
        try "a".write(to: okFile, atomically: true, encoding: .utf8)
        try "b".write(to: badFile, atomically: true, encoding: .utf8)
        let okItem = try #require(await scanned(okFile.path))
        let badItem = try #require(await scanned(badFile.path))
        try "rewritten".write(to: badFile, atomically: true, encoding: .utf8)

        let log = CleanAuditLog(directory: logDir)
        _ = try await CleanAuditLog.withLog(log) {
            try await TestCleaner().clean([okItem, badItem])
        }

        let lines = try String(contentsOf: log.fileURL, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        let first = try #require(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        let second = try #require(try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        #expect(first["path"] as? String == okFile.path)
        #expect(first["ok"] as? Bool == true)
        #expect(first["error"] == nil)
        #expect(second["path"] as? String == badFile.path)
        #expect(second["ok"] as? Bool == false)
        #expect(second["error"] as? String == FileIdentityValidator.changedReason)
        #expect(second["method"] as? String == "trash")
        removeFromTrash(named: okName)
    }

    @Test func defaultLogLocationGainsALineAfterARealClean() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = "default-log-\(UUID().uuidString).txt"
        let file = dir.appendingPathComponent(name)
        try "temp".write(to: file, atomically: true, encoding: .utf8)
        let item = try #require(await scanned(file.path))

        // No `withLog`: this is the path production uses.
        _ = try await TestCleaner().clean([item])
        removeFromTrash(named: name)

        let logURL = CleanAuditLog().fileURL
        let contents = try String(contentsOf: logURL, encoding: .utf8)
        #expect(contents.contains(file.path))

        // Clean up after ourselves: drop only this test's line (the path embeds a
        // fresh UUID), leaving any real entries untouched.
        let kept = contents.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.contains(name) }
            .map { String($0) + "\n" }
            .joined()
        try kept.write(to: logURL, atomically: true, encoding: .utf8)
    }
}
