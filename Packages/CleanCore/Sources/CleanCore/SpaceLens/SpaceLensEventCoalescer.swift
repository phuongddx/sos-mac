import Foundation

/// Reduces FSEvents change paths to the subtree roots a partial rescan must
/// re-walk (Space Lens #7, the full variant).
///
/// The rule is deliberately simple and total: every change to an item lives
/// inside some directory the scan already knows, so the affected subtree for
/// a changed path is the deepest *known* directory that is the path itself
/// or one of its ancestors — which covers every case without parsing event
/// flags:
///
/// - a write to `/root/a/b.txt` maps to `/root/a` (the file's parent);
/// - a file or directory created under `/root/a` maps to `/root/a`;
/// - a deleted or renamed-away directory `/root/a/old` maps to `/root/a/old`
///   itself (the partial rescan of a gone root returns nothing, which removes
///   its subtree from the merged map);
/// - a directory whose contents changed (`…/a` reported by FSEvents) maps to
///   `/root/a` itself;
/// - a deep brand-new chain (`/root/a/b/c`) maps to the nearest ancestor the
///   scan knows (`/root/a`), and re-walking that ancestor picks up the chain.
///
/// Roots that overlap are reduced to the top-most one, so a batch never
/// rescans the same bytes twice. Pure and `Sendable`: no I/O, no flags, no
/// clock — FSEvents' own latency window does the time-based coalescing.
public struct SpaceLensEventCoalescer: Sendable {

    public init() {}

    /// The minimal set of subtree roots to re-walk for `changedPaths`.
    ///
    /// `knownDirectoryPaths` is every directory path the current map holds
    /// (including the scan root). Paths outside the scan root are dropped —
    /// FSEvents only reports the watched tree, but the reduction fails closed
    /// rather than ever handing the updater a path the scan never covered.
    public func subtreeRoots(
        changedPaths: [String],
        knownDirectoryPaths: Set<String>,
        scanRootPath: String
    ) -> Set<String> {
        let root = Self.standardized(scanRootPath)
        guard !root.isEmpty else { return [] }
        let known = Set(knownDirectoryPaths.map(Self.standardized))

        var selected: Set<String> = []
        for rawPath in changedPaths {
            let path = Self.standardized(rawPath)
            guard Self.isPath(path, atOrUnder: root) else { continue }
            guard let deepest = deepestKnownDirectory(for: path, known: known, root: root) else {
                continue
            }
            selected.insert(deepest)
        }

        // A root nested inside another selected root is already covered by it.
        return selected.filter { candidate in
            !selected.contains { other in
                other != candidate && Self.isPath(candidate, strictlyUnder: other)
            }
        }
    }

    // MARK: - Path walk

    /// The deepest directory in `known` that is `path` itself or an ancestor
    /// of it. `nil` only when the scan root itself is unknown (a map without
    /// even its root cannot be partially updated).
    private func deepestKnownDirectory(for path: String, known: Set<String>, root: String) -> String? {
        if known.contains(path) { return path }
        var current = (path as NSString).deletingLastPathComponent
        // Walk up to (and including) the scan root; the loop below checks
        // `current` at every level, and the root check last makes the total
        // rule explicit even if `root` were somehow absent from `known`.
        while current != root && current.count > 1 {
            if known.contains(current) { return current }
            current = (current as NSString).deletingLastPathComponent
        }
        return known.contains(root) ? root : nil
    }

    // MARK: - Standardization

    /// The same light normalization the scanner applies to its root: strips
    /// trailing slashes and redundant separators so prefix checks compare
    /// like-for-like. (`NSString.standardizingPath` also resolves `..` and
    /// `~`, neither of which FSEvents reports, but the scanner's own root
    /// has already been through it, so the coalescer must match.)
    static func standardized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }

    /// `path == root` or `path` is inside `root`. Handles the scan root being
    /// `/` (plain prefix appending would produce `//`).
    static func isPath(_ path: String, atOrUnder root: String) -> Bool {
        if path == root { return true }
        if root == "/" { return path.hasPrefix("/") && path != "/" }
        return path.hasPrefix(root + "/")
    }

    static func isPath(_ path: String, strictlyUnder root: String) -> Bool {
        if root == "/" { return path.hasPrefix("/") && path != "/" }
        return path.hasPrefix(root + "/")
    }
}
