import Foundation

/// Builds an `ArenaTree` (plus a directory-path → node-index map) from a flat
/// item list (Space Lens #7, the full variant).
///
/// Extracted verbatim from `DiskTreeScanner.buildTree` so a full scan and a
/// partial-rescan rebuild share one tree-construction path: the same root
/// node, the same hard-link dedup, the same parent lookup and the same
/// directory-size recompute. A partial update that rebuilds the tree through
/// this type therefore shows exactly what a fresh full scan of the same
/// items would show — no second interpretation of the list.
///
/// `items` must list every parent before its children (an ascending path
/// sort guarantees this); entries whose parent is missing are skipped, as
/// they are during a live FTS walk.
public struct SpaceLensTreeBuilder: Sendable {

    public struct BuildResult: Sendable {
        public let tree: ArenaTree
        /// Every directory path in the tree (including the scan root, at
        /// index 0) → its node index. The live-update path uses it to find a
        /// changed subtree's node and to remap navigation after a rebuild.
        public let directoryIndexByPath: [String: Int32]
    }

    /// Identity of a hard-linked inode — the same inode number on two
    /// devices is two different files.
    private struct FileIdentity: Hashable {
        let deviceID: UInt64
        let inode: UInt64
    }

    public init() {}

    public func build(rootPath: String, items: [ScanItem]) -> BuildResult {
        var arena = ArenaTree()
        var indexByPath: [String: Int32] = [:]

        let rootComponent = (rootPath as NSString).lastPathComponent
        let rootIndex = arena.addNode(
            pathComponent: rootComponent.isEmpty ? rootPath : rootComponent,
            size: 0,
            kind: .directory,
            parentIndex: ArenaTree.Node.noIndex
        )
        indexByPath[rootPath] = rootIndex

        // Regular files whose inode was already counted in this build. The
        // first link keeps its allocated size; later links add 0 to the tree
        // (the flat item list still reports every link) so the map's total
        // matches `du` instead of multiplying hard-linked data.
        var seenFiles = Set<FileIdentity>()

        for item in items {
            let parentPath = (item.path as NSString).deletingLastPathComponent
            guard let parentIndex = indexByPath[parentPath] else { continue }

            let component = (item.path as NSString).lastPathComponent
            // Directories start at 0 and get their real total from
            // recomputeDirectorySizes() below; files carry their true size.
            var size: Int64 = item.kind == .directory ? 0 : item.size
            if item.kind == .file, let deviceID = item.deviceID, let inode = item.inode {
                if !seenFiles.insert(FileIdentity(deviceID: deviceID, inode: inode)).inserted {
                    size = 0
                }
            }
            let nodeIndex = arena.addNode(
                pathComponent: component,
                size: size,
                kind: item.kind,
                parentIndex: parentIndex,
                isDataless: item.isDataless
            )

            if item.kind == .directory {
                indexByPath[item.path] = nodeIndex
            }
        }

        arena.recomputeDirectorySizes()
        return BuildResult(tree: arena, directoryIndexByPath: indexByPath)
    }
}
