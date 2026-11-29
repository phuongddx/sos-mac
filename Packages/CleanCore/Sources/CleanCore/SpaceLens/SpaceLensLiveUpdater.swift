import Foundation

/// One live update of the Space Lens map: coalesce changed paths into
/// subtree roots, re-walk those subtrees, and rebuild the merged map
/// (Space Lens #7, the full variant).
///
/// The existing safety layers are untouched and still bind:
///
/// - **Fingerprint revalidation** — `Cleaner.clean(_:)` revalidates every
///   item against its scan identity right before it moves; this type only
///   *reads* the filesystem to refresh the map and never modifies anything.
/// - **Scan-id gate** — the caller assigns a new scan id after applying an
///   update, so a cart chosen on the pre-update map is refused at clean.
/// - **Mount boundary** — subtree roots whose `lstat` device differs from
///   the scan root's device are skipped, and each partial re-walk itself
///   uses the same `FTS_XDEV` walk as the full scan, so an update can never
///   pull in a nested volume the scan never covered.
///
/// Fail closed on the unknowns: a snapshot without the root's device (the
/// scan could not `lstat` its own root) produces no update at all, and a
/// subtree root that lstats to a *different* device (a mount that replaced
/// it) is skipped. A subtree root that cannot be `lstat`-ed at all is gone
/// or unreadable — its (empty) partial walk removes it from the merged map,
/// the same truth a fresh full scan would tell.
public struct SpaceLensLiveUpdater: Sendable {

    /// Everything one update needs to know about the map it is updating.
    public struct Snapshot: Sendable {
        public let rootPath: String
        /// The scan root's `st_dev`, captured when the scan completed.
        /// `nil` means unknown → every update fails closed (returns `nil`).
        public let rootDeviceID: UInt64?
        public let items: [ScanItem]
        /// Every directory path the map holds, including the scan root.
        public let knownDirectoryPaths: Set<String>

        public init(
            rootPath: String,
            rootDeviceID: UInt64?,
            items: [ScanItem],
            knownDirectoryPaths: Set<String>
        ) {
            self.rootPath = rootPath
            self.rootDeviceID = rootDeviceID
            self.items = items
            self.knownDirectoryPaths = knownDirectoryPaths
        }
    }

    /// The new map state after a partial rescan. `changedSubtreeRoots` lists
    /// the roots actually re-walked (post device filter), for logging/tests.
    public struct Update: Sendable {
        public let tree: ArenaTree
        public let items: [ScanItem]
        public let directoryIndexByPath: [String: Int32]
        public let changedSubtreeRoots: [String]
    }

    /// The partial-rescan walk. Defaults to the real FTS walk; tests inject
    /// synthetic streams.
    public typealias Walk = @Sendable (String) -> AsyncStream<ScanItem>
    /// Reads a path's `st_dev`, widened exactly like the scan's identity
    /// fields so values compare equal. Defaults to a real `lstat`.
    public typealias DeviceReader = @Sendable (String) -> UInt64?

    private let walk: Walk
    private let deviceOf: DeviceReader
    private let coalescer = SpaceLensEventCoalescer()
    private let merger = SpaceLensItemMerger()
    private let builder = SpaceLensTreeBuilder()

    public init(
        walk: @escaping Walk = { FTSWrapper.walk(root: $0) },
        deviceOf: @escaping DeviceReader = { Self.lstatDeviceID($0) }
    ) {
        self.walk = walk
        self.deviceOf = deviceOf
    }

    /// Applies one event batch. `nil` when nothing changed (no usable roots,
    /// root device unknown, or the update was cancelled mid-walk) — callers
    /// keep the previous map and do not assign a new scan id.
    public func update(snapshot: Snapshot, changedPaths: [String]) async -> Update? {
        guard let rootDeviceID = snapshot.rootDeviceID else { return nil }

        var roots = coalescer.subtreeRoots(
            changedPaths: changedPaths,
            knownDirectoryPaths: snapshot.knownDirectoryPaths,
            scanRootPath: snapshot.rootPath
        )
        // Mount boundary: never re-walk a subtree that is not on the scan
        // root's device — the case that matters is a directory that was
        // *replaced by a mount* after the scan (its lstat now reports the
        // mounted volume's device, and an FTS_XDEV walk from there would
        // descend that whole foreign volume as its own root device).
        //
        // A subtree root whose lstat *fails* is not foreign — it is gone or
        // now unreadable, exactly what a fresh full scan also could not
        // walk, so it stays and its (empty) partial walk removes it from
        // the merged map, matching full-rescan truth.
        roots = roots.filter { path in
            guard let device = deviceOf(path) else { return true }
            return device == rootDeviceID
        }
        guard !roots.isEmpty else { return nil }

        var replacements: [String: [ScanItem]] = [:]
        for root in roots {
            var items: [ScanItem] = []
            for await item in walk(root) {
                // A cancelled update must not produce partial state: the
                // caller keeps the map it had.
                if Task.isCancelled { return nil }
                // The main map's flat list excludes the scan root's own
                // entry; a replacement for the scan root must match that
                // shape so the merge stays consistent.
                if root == snapshot.rootPath && item.path == snapshot.rootPath { continue }
                items.append(item)
            }
            replacements[root] = items
        }

        let merged = merger.mergedItems(items: snapshot.items, replacements: replacements)
        let built = builder.build(rootPath: snapshot.rootPath, items: merged)
        return Update(
            tree: built.tree,
            items: merged,
            directoryIndexByPath: built.directoryIndexByPath,
            changedSubtreeRoots: roots.sorted()
        )
    }

    /// One `lstat` of `path`, its `st_dev` widened the same way the scan's
    /// identity fields are, so the two compare equal. `nil` on any failure.
    public static func lstatDeviceID(_ path: String) -> UInt64? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return UInt64(bitPattern: Int64(info.st_dev))
    }
}
