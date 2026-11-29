import Foundation
import Testing
@testable import CleanCore

/// `ScanStalenessChecker` (spec §Track C): the lightweight stale-map check over real
/// temp trees, plus the fail-closed-honest failure paths — unknown is never reported
/// stale.
struct ScanStalenessCheckerTests {

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("a nil captured mtime never reports stale (fail-closed-honest)")
    func nilCapturedMtimeIsNeverStale() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(!ScanStalenessChecker().isStale(rootPath: root.path, scannedAtRootMtimeNs: nil))
    }

    @Test("an lstat failure never reports stale (missing or unreadable root)")
    func lstatFailureIsNeverStale() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("stale-gone-\(UUID().uuidString)", isDirectory: true).path

        // The root is gone (and never existed): no proof, no stale claim.
        #expect(!ScanStalenessChecker().isStale(rootPath: missing, scannedAtRootMtimeNs: 123))
        // And the capture itself is `nil`, not a guessed value.
        #expect(ScanStalenessChecker().currentRootMtimeNs(rootPath: missing) == nil)
    }

    @Test("an unchanged root is not stale")
    func unchangedRootIsNotStale() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: 64).write(to: root.appendingPathComponent("a.dat"))

        let checker = ScanStalenessChecker()
        let captured = try #require(checker.currentRootMtimeNs(rootPath: root.path))

        // Reading the map never touches the root's mtime, so a quiet tree stays fresh.
        #expect(!checker.isStale(rootPath: root.path, scannedAtRootMtimeNs: captured))
    }

    @Test("a file added to the root after the capture makes it stale")
    func addedFileMakesRootStale() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: 64).write(to: root.appendingPathComponent("a.dat"))

        let checker = ScanStalenessChecker()
        let captured = try #require(checker.currentRootMtimeNs(rootPath: root.path))

        // The change the lightweight check exists for: a new entry in the root folder
        // bumps the root's own mtime past the captured value.
        try Data(repeating: 0x62, count: 32).write(to: root.appendingPathComponent("added-later.dat"))

        #expect(checker.isStale(rootPath: root.path, scannedAtRootMtimeNs: captured))
    }

    @Test("a file removed from the root after the capture also makes it stale")
    func removedFileMakesRootStale() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let doomed = root.appendingPathComponent("doomed.dat")
        try Data(repeating: 0x61, count: 64).write(to: doomed)

        let checker = ScanStalenessChecker()
        let captured = try #require(checker.currentRootMtimeNs(rootPath: root.path))

        try FileManager.default.removeItem(at: doomed)

        #expect(checker.isStale(rootPath: root.path, scannedAtRootMtimeNs: captured))
    }
}
