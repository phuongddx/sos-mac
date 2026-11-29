import Foundation
import Testing
@testable import CleanCore

/// The full #7 variant's flat-list merge: a partial rescan swaps one subtree
/// for its new items, an empty replacement removes it, and the merged list
/// stays parent-before-child. Pure logic over synthetic items.
struct SpaceLensItemMergerTests {

    private let root = "/Users/ana/Scan"

    private func item(_ path: String, size: Int64 = 4096, kind: ScanItemKind = .file) -> ScanItem {
        ScanItem(path: path, size: size, kind: kind)
    }

    private func tree() -> [ScanItem] {
        [
            item("\(root)", size: 0, kind: .directory),
            item("\(root)/a.txt"),
            item("\(root)/Nested", size: 0, kind: .directory),
            item("\(root)/Nested/b.txt"),
            item("\(root)/Nested/c.txt"),
            item("\(root)/Other", size: 0, kind: .directory),
            item("\(root)/Other/d.txt"),
        ]
    }

    @Test func replacementSwapsTheSubtree() {
        let merged = SpaceLensItemMerger().mergedItems(
            items: tree(),
            replacements: [
                "\(root)/Nested": [
                    item("\(root)/Nested", size: 0, kind: .directory),
                    item("\(root)/Nested/b.txt", size: 8192),
                    item("\(root)/Nested/new.txt", size: 8192),
                ]
            ]
        )

        let paths = merged.map(\.path)
        #expect(!paths.contains("\(root)/Nested/c.txt"))
        #expect(paths.contains("\(root)/Nested/new.txt"))
        #expect(merged.first { $0.path == "\(root)/Nested/b.txt" }?.size == 8192)
        // Untouched siblings survive.
        #expect(paths.contains("\(root)/Other/d.txt"))
    }

    @Test func emptyReplacementRemovesTheSubtree() {
        let merged = SpaceLensItemMerger().mergedItems(
            items: tree(),
            replacements: ["\(root)/Nested": []]
        )
        let paths = merged.map(\.path)
        #expect(!paths.contains { $0.hasPrefix("\(root)/Nested") })
        #expect(paths.contains("\(root)/Other/d.txt"))
    }

    @Test func disjointRootsMergeTogether() {
        let merged = SpaceLensItemMerger().mergedItems(
            items: tree(),
            replacements: [
                "\(root)/Nested": [
                    item("\(root)/Nested", size: 0, kind: .directory),
                    item("\(root)/Nested/only.txt", size: 4096),
                ],
                "\(root)/Other": [
                    item("\(root)/Other", size: 0, kind: .directory),
                    item("\(root)/Other/only.txt", size: 4096),
                ],
            ]
        )
        let paths = merged.map(\.path)
        #expect(paths.contains("\(root)/Nested/only.txt"))
        #expect(paths.contains("\(root)/Other/only.txt"))
        #expect(!paths.contains("\(root)/a.txt".appending("x")))
    }

    @Test func resultIsSortedParentsBeforeChildren() {
        // Deliberately scrambled input order.
        let scrambled = [
            item("\(root)/Nested/Deep/leaf.txt"),
            item("\(root)/Nested", size: 0, kind: .directory),
            item("\(root)/a.txt"),
            item("\(root)/Nested/Deep", size: 0, kind: .directory),
            item("\(root)", size: 0, kind: .directory),
        ]
        let merged = SpaceLensItemMerger().mergedItems(items: scrambled, replacements: [:])
        #expect(merged.map(\.path) == scrambled.map(\.path).sorted())
    }

    @Test func overlappingReplacementRootsKeepOneCopyPerPath() {
        let nestedItems = [
            item("\(root)/Nested", size: 0, kind: .directory),
            item("\(root)/Nested/b.txt", size: 4096),
        ]
        let merged = SpaceLensItemMerger().mergedItems(
            items: tree(),
            replacements: [
                // Overlap the coalescer would never produce: both roots cover
                // Nested's items. The merge must stay duplicate-free anyway.
                "\(root)": [item("\(root)", size: 0, kind: .directory)] + nestedItems,
                "\(root)/Nested": nestedItems,
            ]
        )
        let nestedCount = merged.filter { $0.path == "\(root)/Nested" }.count
        #expect(nestedCount == 1)
        #expect(merged.filter { $0.path == "\(root)/Nested/b.txt" }.count == 1)
    }

    @Test func noReplacementsReturnsTheSameItemsParentFirst() {
        let items = tree()
        let merged = SpaceLensItemMerger().mergedItems(items: items, replacements: [:])
        #expect(merged.map(\.path) == items.map(\.path).sorted())
        #expect(Set(merged.map(\.path)) == Set(items.map(\.path)))
    }

    @Test func scanRootReplacementReplacesTheWholeList() {
        // Root replacement degenerates into a full rescan's list (root entry
        // excluded, exactly like a fresh full scan).
        let merged = SpaceLensItemMerger().mergedItems(
            items: tree(),
            replacements: [
                root: [
                    item("\(root)/fresh.txt"),
                ]
            ]
        )
        #expect(merged.map(\.path) == ["\(root)/fresh.txt"])
    }
}
