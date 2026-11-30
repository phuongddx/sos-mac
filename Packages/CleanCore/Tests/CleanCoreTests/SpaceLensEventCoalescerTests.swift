import Foundation
import Testing
@testable import CleanCore

/// The full #7 variant's path reduction: every changed path maps to the
/// deepest known directory at or above it, and overlapping roots collapse.
/// Pure logic — no filesystem, no FSEvents, no clock.
struct SpaceLensEventCoalescerTests {

    private let root = "/Users/ana/Scan"
    private let known: Set<String> = [
        "/Users/ana/Scan",
        "/Users/ana/Scan/Nested",
        "/Users/ana/Scan/Nested/Deep",
        "/Users/ana/Scan/Other",
    ]

    @Test func fileEventMapsToItsParentDirectory() {
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: ["\(root)/Nested/b.txt"],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == ["\(root)/Nested"])
    }

    @Test func directoryEventMapsToTheDirectoryItself() {
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: ["\(root)/Nested"],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == ["\(root)/Nested"])
    }

    @Test func deletedKnownDirectoryMapsToItself() {
        // A removed subtree's own path still maps to itself: the partial
        // rescan of a gone root returns nothing, which removes it.
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: ["\(root)/Other"],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == ["\(root)/Other"])
    }

    @Test func deepNewChainMapsToNearestKnownAncestor() {
        // mkdir -p Nested/Deep/Brand/New: only Nested/Deep is known.
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: ["\(root)/Nested/Deep/Brand/New"],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == ["\(root)/Nested/Deep"])
    }

    @Test func newFileDirectlyInRootMapsToRoot() {
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: ["\(root)/new.txt"],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == [root])
    }

    @Test func rootEventMapsToTheScanRoot() {
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: [root],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == [root])
    }

    @Test func overlappingRootsCollapseToTheTopMost() {
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: [
                "\(root)/Nested/Deep/x.txt",   // → Nested/Deep
                "\(root)/Nested/y.txt",         // → Nested (covers Nested/Deep)
            ],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == ["\(root)/Nested"])
    }

    @Test func disjointRootsAreKeptSeparately() {
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: [
                "\(root)/Nested/x.txt",
                "\(root)/Other/y.txt",
            ],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == ["\(root)/Nested", "\(root)/Other"])
    }

    @Test func pathsOutsideTheScanRootAreDropped() {
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: [
                "/Users/ana/Elsewhere/x.txt",
                "\(root)/Nested/b.txt",
            ],
            knownDirectoryPaths: known,
            scanRootPath: root
        )
        #expect(roots == ["\(root)/Nested"])
    }

    @Test func trailingSlashesAndOddSeparatorsStillMatch() {
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: ["\(root)/Nested//b.txt/"],
            knownDirectoryPaths: known,
            scanRootPath: "\(root)/",
        )
        #expect(roots == ["\(root)/Nested"])
    }

    @Test func volumeRootScanRootMatchesEverythingUnderIt() {
        // Scanning a volume root: the boundary check must not build "//".
        let roots = SpaceLensEventCoalescer().subtreeRoots(
            changedPaths: ["/Volumes/Backup/a.txt"],
            knownDirectoryPaths: ["/Volumes/Backup", "/Volumes/Backup/Photos"],
            scanRootPath: "/Volumes/Backup"
        )
        #expect(roots == ["/Volumes/Backup"])
    }
}
