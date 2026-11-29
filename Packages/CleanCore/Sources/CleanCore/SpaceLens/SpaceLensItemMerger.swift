import Foundation

/// Merges a partial rescan's flat items into the scan's flat item list
/// (Space Lens #7, the full variant).
///
/// The map's flat list is the single source the tree is (re)built from, so a
/// partial update is exactly one operation on that list: remove every item
/// at or under each re-scanned subtree root, then insert that subtree's new
/// items. An empty replacement therefore *removes* a deleted subtree, and a
/// replacement whose root equals the scan root degenerates into a full
/// rescan's list.
///
/// The result is sorted by path so parents always precede children: a plain
/// ascending string sort guarantees every prefix (an ancestor path) sorts
/// before its extensions, which is the only ordering invariant the tree
/// builder needs. Pure and `Sendable`.
public struct SpaceLensItemMerger: Sendable {

    public init() {}

    /// The merged list: `items` with every entry at or under a replacement
    /// root swapped for that root's new items. The result is always sorted
    /// parents-before-children, whatever the input order — that is the one
    /// ordering invariant the tree builder needs.
    ///
    /// Replacement roots are applied in sorted-key order for determinism,
    /// and duplicate paths (possible only when overlapping roots are passed
    /// in despite the coalescer's reduction) keep the first occurrence.
    public func mergedItems(items: [ScanItem], replacements: [String: [ScanItem]]) -> [ScanItem] {
        guard !replacements.isEmpty else { return items.sorted { $0.path < $1.path } }

        let roots = replacements.keys.map(Self.standardized)

        func isUnderReplacement(_ path: String) -> Bool {
            let standardized = Self.standardized(path)
            return roots.contains { standardized == $0 || standardized.hasPrefix($0 + "/") }
        }

        var merged = items.filter { !isUnderReplacement($0.path) }
        var present = Set(merged.map(\.path))

        for key in replacements.keys.sorted() {
            for item in replacements[key] ?? [] where present.insert(item.path).inserted {
                merged.append(item)
            }
        }

        return merged.sorted { $0.path < $1.path }
    }

    static func standardized(_ path: String) -> String {
        (path as NSString).standardizingPath
    }
}
