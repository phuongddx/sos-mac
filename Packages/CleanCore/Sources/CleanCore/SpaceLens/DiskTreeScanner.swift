import Foundation

/// Builds an `ArenaTree` from a single `FTSWrapper` pass over `rootPath`.
/// Also conforms to `Scanner` (returning the same pass's flat items) so it
/// composes with the rest of CleanCore's scanner-based tooling, but Space
/// Lens itself consumes `buildTree()` for the hierarchical view.
public struct DiskTreeScanner: Scanner {
    public let rootPath: String
    /// The entry source. Defaults to the real FTS walk; tests inject a
    /// synthetic stream for cases a temp dir can't produce (SF_DATALESS).
    private let walk: @Sendable (String) -> AsyncStream<ScanItem>

    public init(rootPath: String) {
        self.init(rootPath: rootPath, walk: { FTSWrapper.walk(root: $0) })
    }

    init(rootPath: String, walk: @escaping @Sendable (String) -> AsyncStream<ScanItem>) {
        self.walk = walk
        // Normalizes away things like a trailing slash or redundant "//" —
        // buildTree() matches a child's `deletingLastPathComponent` against
        // this exact string to find its parent node, so any inconsistency
        // here would silently drop that child's whole subtree.
        self.rootPath = (rootPath as NSString).standardizingPath
    }

    public func scan() async throws -> [ScanItem] {
        let result = await buildTree()
        return result.items
    }

    /// `onProgress` reports the running scanned-item count every 2,000 items
    /// — a full home directory can legitimately take a long time (real
    /// disks, iCloud placeholder files, large `~/Library` trees), and
    /// without live feedback a slow-but-working scan is indistinguishable
    /// from a hung one in the UI.
    ///
    /// The tree itself is built by `SpaceLensTreeBuilder` — the one shared
    /// construction path — so a partial-rescan rebuild through the same
    /// builder is pixel-identical in shape to what this full scan produced.
    public func buildTree(onProgress: (@Sendable (ScanProgress) -> Void)? = nil) async -> (
        tree: ArenaTree, items: [ScanItem], directoryIndexByPath: [String: Int32]
    ) {
        var items: [ScanItem] = []

        for await item in walk(rootPath) {
            // AsyncStream's `for await` doesn't stop on its own just because
            // the enclosing Task was cancelled — it only stops once this loop
            // itself breaks, which then lets the stream's onTermination fire
            // and cancel FTSWrapper's underlying walk. Without this check, a
            // cancelled Space Lens scan on a slow/spinning drive would keep
            // walking the full tree in the background regardless.
            if Task.isCancelled { break }
            // The walk yields the root entry itself; the tree builder makes
            // its own root node from `rootPath`, so the flat list keeps only
            // the entries *under* the root.
            guard item.path != rootPath else { continue }
            items.append(item)

            if let onProgress, items.count % 2000 == 0 {
                onProgress(ScanProgress(itemsProcessed: items.count, totalItems: nil, currentPath: nil))
            }
        }

        let built = SpaceLensTreeBuilder().build(rootPath: rootPath, items: items)
        return (built.tree, items, built.directoryIndexByPath)
    }
}
