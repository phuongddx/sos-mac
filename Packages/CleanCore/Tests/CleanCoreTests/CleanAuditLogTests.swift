import Foundation
import Testing
@testable import CleanCore

struct CleanAuditLogTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("audit-\(UUID().uuidString)", isDirectory: true)
        return dir // deliberately not created: record(entry:) must create it
    }

    private func lines(of url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    private func object(_ line: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    @Test func successLineHasTheDocumentedShape() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = CleanAuditLog(directory: dir)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000.5)

        log.record(entry: .init(timestamp: stamp, path: "/Users/x/a b/é.txt", size: 1234,
                                kind: .file, ok: true))

        let all = try lines(of: log.fileURL)
        #expect(all.count == 1)
        let json = try object(all[0])
        #expect(json["ts"] as? String == "2023-11-14T22:13:20.500Z")
        #expect(json["path"] as? String == "/Users/x/a b/é.txt")
        #expect(json["size"] as? Int == 1234)
        #expect(json["kind"] as? String == "file")
        #expect(json["ok"] as? Bool == true)
        #expect(json["error"] == nil)
        #expect(json["method"] as? String == "trash")
        // Forward slashes are not escaped — the line stays human-readable.
        #expect(all[0].contains("/Users/x/a b/"))
    }

    @Test func failureLineCarriesOkFalseAndTheReason() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = CleanAuditLog(directory: dir)

        log.record(entry: .init(path: "/p", size: 0, kind: .directory, ok: false,
                                error: FileIdentityValidator.changedReason))

        let json = try object(try #require(try lines(of: log.fileURL).first))
        #expect(json["ok"] as? Bool == false)
        #expect(json["error"] as? String == FileIdentityValidator.changedReason)
        #expect(json["kind"] as? String == "directory")
    }

    @Test func newlinesInAPathStayOnOneLine() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = CleanAuditLog(directory: dir)

        log.record(entry: .init(path: "/tmp/odd\nname", size: 1, kind: .file, ok: true))

        let all = try lines(of: log.fileURL)
        #expect(all.count == 1)
        #expect(try object(all[0])["path"] as? String == "/tmp/odd\nname")
    }

    @Test func appendsDoNotClobber() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = CleanAuditLog(directory: dir)

        log.record(entry: .init(path: "/one", size: 1, kind: .file, ok: true))
        // A second instance on the same directory appends, never truncates.
        CleanAuditLog(directory: dir).record(entry: .init(path: "/two", size: 2, kind: .file, ok: true))

        let paths = try lines(of: log.fileURL).map { try object($0)["path"] as? String }
        #expect(paths == ["/one", "/two"])
    }

    @Test func fileIsPrivateToTheUser() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = CleanAuditLog(directory: dir)
        log.record(entry: .init(path: "/one", size: 1, kind: .file, ok: true))

        let attributes = try FileManager.default.attributesOfItem(atPath: log.fileURL.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
    }

    @Test func rotatesPastTheThresholdKeepingOneGeneration() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = CleanAuditLog(directory: dir, maxFileBytes: 400)

        // Each line is roughly 120+ bytes; write until the rotation has happened twice.
        for index in 0..<30 {
            log.record(entry: .init(path: "/rotation/file-\(index)", size: Int64(index),
                                    kind: .file, ok: true))
        }

        let fm = FileManager.default
        #expect(fm.fileExists(atPath: log.fileURL.path))
        #expect(fm.fileExists(atPath: log.rotatedFileURL.path))
        // Only one previous generation exists.
        let names = try fm.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == [CleanAuditLog.rotatedFileName, CleanAuditLog.fileName].sorted())

        // Rotation never loses the newest entry, and neither file is absurdly large.
        let current = try lines(of: log.fileURL)
        #expect(try object(try #require(current.last))["path"] as? String == "/rotation/file-29")
        let currentSize = try fm.attributesOfItem(atPath: log.fileURL.path)[.size] as? Int64 ?? 0
        #expect(currentSize <= 400 + 400)
        // The rotated file holds older, complete lines.
        for line in try lines(of: log.rotatedFileURL) { _ = try object(line) }
    }

    @Test func belowTheThresholdNeverRotates() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = CleanAuditLog(directory: dir)

        for index in 0..<20 {
            log.record(entry: .init(path: "/small/\(index)", size: 1, kind: .file, ok: true))
        }

        #expect(!FileManager.default.fileExists(atPath: log.rotatedFileURL.path))
        #expect(try lines(of: log.fileURL).count == 20)
    }

    @Test func concurrentAppendsKeepEveryLine() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = CleanAuditLog(directory: dir)
        let total = 400

        await withTaskGroup(of: Void.self) { group in
            for index in 0..<total {
                group.addTask {
                    // A fresh instance per task: the lock is process-wide, not per value.
                    CleanAuditLog(directory: dir).record(
                        entry: .init(path: "/concurrent/\(index)", size: Int64(index),
                                     kind: .file, ok: index % 2 == 0,
                                     error: index % 2 == 0 ? nil : "reason \(index)"))
                }
            }
        }

        let all = try lines(of: log.fileURL)
        #expect(all.count == total)
        // Every line is intact JSON and every index appears exactly once.
        let indexes = try all.map { line -> Int in
            let path = try #require(try object(line)["path"] as? String)
            return try #require(Int(path.replacingOccurrences(of: "/concurrent/", with: "")))
        }
        #expect(Set(indexes) == Set(0..<total))
    }
}
