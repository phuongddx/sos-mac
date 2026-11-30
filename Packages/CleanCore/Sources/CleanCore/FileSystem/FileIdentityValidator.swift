import Darwin
import Foundation

/// Delete-time revalidation (Space Lens safety, Track A #1 and #2).
///
/// Eligibility is decided when the user *selects* an item, but a file can be
/// replaced, rewritten or swapped for a symlink between review and confirm. This
/// type re-checks the item on disk immediately before `Cleaner.clean(_:)` moves
/// it to the Trash:
///
/// - **#1 identity** — `lstat` the path and compare `st_dev`, `st_ino`, the file
///   kind and `st_mtime` (ns) with what the scan captured. Any mismatch, or an
///   `lstat` failure, rejects the item. `lstat` (never `stat`) matches the
///   walker's `FTS_PHYSICAL` semantics: symlinks are not followed.
/// - **#2 descendants** — for a directory unit, re-walk the subtree and reject
///   the *whole* unit if any descendant is cloud-only (`SF_DATALESS`), sits on
///   another device, or could not be read.
///
/// Fail-closed throughout: unknown is never "fine" once identity was captured.
/// The one deliberate opt-out is an item that carries no identity at all
/// (non-FTS scanners such as the Uninstaller) — it keeps the old behavior.
///
/// This type only *decides*. It never deletes, moves or modifies anything.
public struct FileIdentityValidator: Sendable {

    // MARK: - Copy (final, user-facing)

    public static let changedReason =
        "This item changed since the scan and wasn't moved to the Trash."
    public static let datalessDescendantReason =
        "A file inside this folder is cloud-only, so the folder wasn't moved."
    public static let unreadableDescendantReason =
        "A file inside this folder couldn't be checked, so the folder wasn't moved."
    public static let otherVolumeDescendantReason =
        "Part of this folder is on another volume, so the folder wasn't moved."

    /// The subtree walker. Receives the root path and a callback it must invoke
    /// with the path of every entry it could not read; returns the entries it
    /// did read. The default is `FTSWrapper.walk`; tests inject synthetic trees.
    public typealias Walk = @Sendable (
        _ root: String,
        _ onUnreadable: @escaping @Sendable (String) -> Void
    ) -> AsyncStream<ScanItem>

    private let walk: Walk

    public init(
        walk: @escaping Walk = { root, onUnreadable in
            FTSWrapper.walk(root: root, onUnreadable: onUnreadable)
        }
    ) {
        self.walk = walk
    }

    // MARK: - Entry points

    /// The full pre-trash check: identity (#1), then — for a directory with
    /// identity — the descendant walk (#2). `nil` means the item may proceed.
    public func validate(_ item: ScanItem) async -> String? {
        if let reason = rejectionReason(for: item) { return reason }
        return await descendantRejectionReason(for: item)
    }

    /// #1 — `nil` when the item may proceed to the Trash, or a user-facing reason
    /// when what is on disk no longer matches the scan.
    ///
    /// An item is only checked when it carries identity (`deviceID` and `inode`
    /// both captured); otherwise the check is skipped. `mtimeNanoseconds` is
    /// compared too when the scan captured it.
    public func rejectionReason(for item: ScanItem) -> String? {
        guard let expectedDevice = item.deviceID, let expectedInode = item.inode else {
            return nil
        }

        var info = stat()
        guard lstat(item.path, &info) == 0 else { return Self.changedReason }

        // Same widening as cfts.h's `(uint64_t)st_dev` (sign-extends a negative
        // dev_t), so values captured by FTSWrapper compare equal here.
        guard UInt64(bitPattern: Int64(info.st_dev)) == expectedDevice
        else { return Self.changedReason }
        guard UInt64(info.st_ino) == expectedInode else { return Self.changedReason }
        guard Self.kind(of: info) == item.kind else { return Self.changedReason }

        if let expectedMtime = item.mtimeNanoseconds,
           Self.mtimeNanoseconds(of: info) != expectedMtime {
            return Self.changedReason
        }
        return nil
    }

    /// #2 — only for a `.directory` item that carries identity; every other item
    /// returns `nil`. Rejects the whole unit if any descendant is dataless, on a
    /// different device than the directory, or unreadable (or the walk produced
    /// nothing at all, which means the directory itself could not be walked).
    public func descendantRejectionReason(for item: ScanItem) async -> String? {
        guard item.kind == .directory,
              let unitDevice = item.deviceID,
              item.inode != nil
        else { return nil }

        let unreadable = UnreadableFlag()
        var sawEntry = false
        var reason: String?

        for await entry in walk(item.path, { _ in unreadable.set() }) {
            sawEntry = true
            if entry.isDataless {
                reason = Self.datalessDescendantReason
                break
            }
            guard let device = entry.deviceID else {
                // No stat data for a descendant: identity unknown → fail closed.
                reason = Self.unreadableDescendantReason
                break
            }
            if device != unitDevice {
                reason = Self.otherVolumeDescendantReason
                break
            }
        }

        if let reason { return reason }
        if unreadable.isSet || !sawEntry { return Self.unreadableDescendantReason }
        return nil
    }

    // MARK: - stat helpers

    private static func kind(of info: stat) -> ScanItemKind {
        switch info.st_mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFLNK: .symlink
        default: .file
        }
    }

    private static func mtimeNanoseconds(of info: stat) -> Int64 {
        Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    }
}

/// A thread-safe one-way flag: the walk reports unreadable entries from its own
/// task while the validator is consuming the stream.
private final class UnreadableFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
