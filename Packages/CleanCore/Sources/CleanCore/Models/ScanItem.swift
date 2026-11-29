import Foundation

public enum ScanItemKind: String, Sendable, Codable {
    case file
    case directory
    case symlink
}

public struct ScanItem: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let path: String
    public let size: Int64
    public let kind: ScanItemKind
    public let lastAccessed: Date?
    /// st_mtime — when the file's *content* last changed, distinct from
    /// lastAccessed (st_atime, which a mere read/view bumps). Duplicate
    /// Finder's "keep newest" heuristic needs this one specifically: using
    /// atime there would make a duplicate you just viewed in Preview look
    /// "newest" regardless of which copy is actually more recent.
    public let lastModified: Date?
    public let severity: Severity
    /// Human-readable origin (e.g. a JunkRule's label) so the UI can show
    /// *why* something is flaggable instead of a bare path.
    public let sourceLabel: String?
    /// True when deleting this item needs the Phase 8 privileged helper
    /// (root-owned paths) — lets the UI disable selection until that lands.
    public let requiresPrivilegedHelper: Bool

    /// st_dev — the device the file's inode lives on. Together with `inode`
    /// this is the stable identity used to revalidate an item right before
    /// it moves to the Trash (a path can be replaced by a different file;
    /// dev+ino cannot). `nil` for scanners that don't capture stat identity.
    public let deviceID: UInt64?

    /// st_ino — see `deviceID`. Zero is never a real inode on APFS/HFS+,
    /// so the FTS wrapper maps it to `nil` ("no stat data").
    public let inode: UInt64?

    /// st_nlink — how many hard links share this inode. >1 marks a
    /// hard-linked file: size aggregation must count the inode's blocks
    /// only once per scan (Track B), and reviewers can show the link count.
    public let linkCount: UInt32?

    /// True when st_flags has SF_DATALESS — an iCloud/evict-style
    /// placeholder whose contents are not on this volume. These items are
    /// mapped but never cleanable (fail-closed: a trashed placeholder is
    /// not recoverable from the Trash).
    public let isDataless: Bool

    /// st_mtimespec (seconds + nanoseconds) as nanoseconds since epoch —
    /// the exact-resolution counterpart of `lastModified` for identity
    /// comparison. `Date` keeps sub-second precision but round-trips
    /// through Double; this field is lossless.
    public let mtimeNanoseconds: Int64?

    public init(
        path: String,
        size: Int64,
        kind: ScanItemKind,
        lastAccessed: Date? = nil,
        lastModified: Date? = nil,
        severity: Severity = .safe,
        sourceLabel: String? = nil,
        requiresPrivilegedHelper: Bool = false,
        deviceID: UInt64? = nil,
        inode: UInt64? = nil,
        linkCount: UInt32? = nil,
        isDataless: Bool = false,
        mtimeNanoseconds: Int64? = nil
    ) {
        self.id = path
        self.path = path
        self.size = size
        self.kind = kind
        self.lastAccessed = lastAccessed
        self.lastModified = lastModified
        self.severity = severity
        self.sourceLabel = sourceLabel
        self.requiresPrivilegedHelper = requiresPrivilegedHelper
        self.deviceID = deviceID
        self.inode = inode
        self.linkCount = linkCount
        self.isDataless = isDataless
        self.mtimeNanoseconds = mtimeNanoseconds
    }
}

public struct CleanResult: Sendable, Codable {
    public let succeeded: [ScanItem]
    public let failed: [FailedItem]

    public struct FailedItem: Sendable, Codable, Hashable {
        public let item: ScanItem
        public let reason: String

        public init(item: ScanItem, reason: String) {
            self.item = item
            self.reason = reason
        }
    }

    public var reclaimedBytes: Int64 {
        succeeded.reduce(0) { $0 + $1.size }
    }

    public init(succeeded: [ScanItem], failed: [FailedItem]) {
        self.succeeded = succeeded
        self.failed = failed
    }
}
