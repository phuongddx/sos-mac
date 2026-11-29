import Foundation

/// Lightweight stale-map detection for Space Lens (spec §Track C — improvement #7's
/// "light" variant). Compares the scan root's directory mtime (`lstat`'s
/// `st_mtimespec`, in nanoseconds) against the value the view model captured when the
/// scan completed: a root folder that changed after the scan (a file added, removed
/// or renamed directly inside it) means the map's numbers may be out of date.
///
/// This is honesty about numbers, not a safety gate: per-item revalidation still
/// guards every delete, and the UI shows an informational badge — it never blocks a
/// clean.
///
/// Known limitation, accepted by the spec and repeated here: a change *deep* in the
/// tree does not touch the root folder's own mtime, so this check can miss it. The
/// per-item safety path never depends on this badge.
public struct ScanStalenessChecker: Sendable {

    public init() {}

    /// The root's current mtime in nanoseconds (`lstat`'s `st_mtimespec`), for the
    /// caller to capture the moment a scan completes. `nil` when the root cannot be
    /// stat'ed — the caller stores the `nil`, and staleness then never claims stale.
    public func currentRootMtimeNs(rootPath: String) -> Int64? {
        lstatMtimeNs(rootPath)
    }

    /// True when the root folder changed since the mtime captured at scan completion.
    ///
    /// Fail-closed-honest on both unknowns: a `nil` captured mtime (nothing to
    /// compare against — "unknown" is reported as "not known stale", never as fresh
    /// and never as stale) and a failed `lstat` (the root may have moved or become
    /// unreadable) both return `false`. The badge claims staleness only when it can
    /// actually prove it.
    public func isStale(rootPath: String, scannedAtRootMtimeNs: Int64?) -> Bool {
        guard let scannedAtRootMtimeNs else { return false }
        guard let currentNs = lstatMtimeNs(rootPath) else { return false }
        return currentNs != scannedAtRootMtimeNs
    }

    /// One `lstat` of `path`, its `st_mtimespec` folded into whole nanoseconds.
    /// Seconds × 10⁹ cannot overflow `Int64` until the year ~2262, so no guard.
    /// `nil` on any `lstat` failure (missing path, unreadable parent, loop).
    private func lstatMtimeNs(_ path: String) -> Int64? {
        var status = stat()
        guard lstat(path, &status) == 0 else { return nil }
        return Int64(status.st_mtimespec.tv_sec) * 1_000_000_000
            + Int64(status.st_mtimespec.tv_nsec)
    }
}
