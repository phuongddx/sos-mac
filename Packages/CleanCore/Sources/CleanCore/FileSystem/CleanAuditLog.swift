import Darwin
import Foundation

/// A durable per-item record of every clean attempt (Space Lens safety, #3).
///
/// One JSON object per line (JSONL), appended with `O_APPEND`:
/// `{"ts":"…","path":"…","size":N,"kind":"file","ok":true,"method":"trash"}`;
/// a failure also carries `"ok":false` and `"error":"<reason>"`.
///
/// - **Where.** `Application Support/SOS Mac/clean-audit.jsonl` — inside the app
///   container under the MAS sandbox, `~/Library/Application Support/SOS Mac/` in
///   development builds. (`~/Library/Logs` is outside the MAS container.)
/// - **Retention.** At more than 5 MB the file is renamed to
///   `clean-audit.1.jsonl` (one previous generation, replaced on the next
///   rotation): two files, about 10 MB at most. It never leaves the device.
/// - **Content.** Paths, sizes and reasons only — never file content.
/// - **Best effort.** `record(entry:)` never throws and never blocks a clean: a
///   log write that fails is dropped rather than turned into a failed delete.
public struct CleanAuditLog: Sendable {

    public struct Entry: Sendable, Equatable {
        public let timestamp: Date
        public let path: String
        public let size: Int64
        public let kind: ScanItemKind
        public let ok: Bool
        /// The failure or rejection reason; `nil` when `ok`.
        public let error: String?

        public init(
            timestamp: Date = Date(),
            path: String,
            size: Int64,
            kind: ScanItemKind,
            ok: Bool,
            error: String? = nil
        ) {
            self.timestamp = timestamp
            self.path = path
            self.size = size
            self.kind = kind
            self.ok = ok
            self.error = error
        }
    }

    public static let fileName = "clean-audit.jsonl"
    public static let rotatedFileName = "clean-audit.1.jsonl"
    public static let defaultMaxFileBytes: Int64 = 5 * 1024 * 1024

    /// `Application Support/SOS Mac`.
    public static var defaultDirectory: URL {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SOS Mac", isDirectory: true)
    }

    /// The log `Cleaner.clean(_:)` writes to: the default location unless a test
    /// scoped another one with `withLog(_:operation:)`.
    public static var current: CleanAuditLog { override ?? CleanAuditLog() }

    @TaskLocal private static var override: CleanAuditLog?

    /// Runs `operation` with `Cleaner.clean(_:)` auditing into `log` instead of the
    /// default location — lets tests assert on a temp directory and keeps their
    /// entries out of the user's real log.
    public static func withLog<T>(
        _ log: CleanAuditLog,
        operation: () async throws -> T
    ) async rethrows -> T {
        try await $override.withValue(log, operation: operation)
    }

    public let directory: URL
    private let maxFileBytes: Int64

    public var fileURL: URL { directory.appendingPathComponent(Self.fileName) }
    public var rotatedFileURL: URL { directory.appendingPathComponent(Self.rotatedFileName) }

    /// - Parameters:
    ///   - directory: Where the log lives; `nil` → `defaultDirectory`.
    ///   - maxFileBytes: Rotation threshold (tests lower it).
    public init(directory: URL? = nil, maxFileBytes: Int64 = CleanAuditLog.defaultMaxFileBytes) {
        self.directory = directory ?? Self.defaultDirectory
        self.maxFileBytes = maxFileBytes
    }

    /// One process-wide lock: rotation (stat → rename → open) must not interleave
    /// with another thread's append. Appends themselves are a single `write(2)`
    /// on an `O_APPEND` descriptor.
    private static let lock = NSLock()

    public func record(entry: Entry) {
        guard let data = Self.encode(entry) else { return }

        Self.lock.lock()
        defer { Self.lock.unlock() }

        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return
        }

        rotateIfNeeded()

        let descriptor = open(fileURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }

        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return
                }
                offset += written
            }
        }
    }

    // MARK: - Private

    /// At more than `maxFileBytes`, the current file replaces `.1` (`rename(2)`
    /// overwrites atomically) and a fresh file starts. Caller holds `lock`.
    private func rotateIfNeeded() {
        var info = stat()
        guard stat(fileURL.path, &info) == 0, Int64(info.st_size) > maxFileBytes else { return }
        _ = rename(fileURL.path, rotatedFileURL.path)
    }

    private struct Line: Encodable {
        let ts: String
        let path: String
        let size: Int64
        let kind: String
        let ok: Bool
        let error: String?
        let method: String
    }

    private static func encode(_ entry: Entry) -> Data? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = Line(
            ts: formatter.string(from: entry.timestamp),
            path: entry.path,
            size: entry.size,
            kind: entry.kind.rawValue,
            ok: entry.ok,
            error: entry.error,
            method: "trash")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard var data = try? encoder.encode(line) else { return nil }
        data.append(0x0A)
        return data
    }
}
