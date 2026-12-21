import AppKit
import Foundation
import Observation
import CleanCore
import TreemapKit

/// Space Lens — plan PR 8 of the UI migration (spec §5.5).
///
/// The file follows the pattern set by the reference screen (Junk & Cache, PR 5):
///
/// 1. **State table** — spec §5.5's lifecycle → `Phase` → what-is-shown table, restated
///    here so the code and the spec can be checked against each other.
/// 2. **`Phase`** — one enum carrying the whole screen state; no screen-state booleans.
/// 3. **`lifecycle`** — a pure, unit-tested `Phase → LifecycleState` mapping that the
///    shared `ModuleScreen` frame renders from.
/// 4. **Fixture states** — `loadFixture(_:)` for each lifecycle state, Debug only
///    (`UITestFixtures.spaceLensRoot` is the fictional tree; nothing real is read).
/// 5. **Snapshots** — the eight states × By Folder / By Type, dark and light.
///
/// | Lifecycle | `Phase` | What is shown |
/// |---|---|---|
/// | `start` | `idle` | "See what fills your disk" · source list: Home, Choose Folder…, external volumes · **Scan** |
/// | `scanning` | `scanning` | "Mapping «folder»…" · "The total isn't known until the scan ends, so there's no percentage." · "Scanned N items…" · **Stop** |
/// | `results` | `results` (items found) | Breadcrumb · segment By Folder / By Type · treemap · legend · inspector · review bar |
/// | `empty` | `results` (empty folder) | scanned-empty: "This folder is empty — «path» has no files in it." · Choose Folder… · cleaned-empty (D5): "You moved everything out of «name»" · Scan Again / Choose Folder… |
/// | `review` | `review` | The **cleanup list** sheet with checkboxes and a Total row (§4.8) |
/// | `cleaning` | `cleaning(selectedCount:)` | "Moving n of N items to the Trash…" + the current path (N5) |
/// | `done` | `done(movedBytes:movedCount:failedCount:)` | stats · **Back to Map** (N7) · Open Trash · Scan Again |
/// | `error` | `failed(message:)` | "Couldn't read «folder»" + the reason · Try Again · Choose Another Folder |
///
/// Safety: nothing is pre-selected (§5.5); the cart only ever holds policy-eligible,
/// non-protected paths; every removal goes through `ProgressiveCleaner` → the one
/// `Cleaner.clean(_:)` extension method, per item, behind the cleanup-list confirmation.
///
/// Live updates (the full #7 variant, after Track B): once a scan completes, an
/// FSEvents watcher coalesces changes under the root and a partial rescan refreshes
/// only the affected subtrees. Each applied update assigns a new scan id, so the
/// existing scan-id gate refuses any cart chosen on the pre-update map; per-item
/// fingerprint revalidation inside `Cleaner.clean` is untouched. In the MAS sandbox
/// the watcher only runs for a root whose security-scoped bookmark is held.
@MainActor
@Observable
final class SpaceLensViewModel {

    // MARK: - Phase (the screen's whole state)

    /// The state machine contract the shared frame maps from (spec §5.5, normative).
    enum Phase: Equatable {
        case idle
        case scanning
        case results
        case review
        case cleaning(selectedCount: Int)
        case done(movedBytes: Int64, movedCount: Int, failedCount: Int)
        case failed(message: String)
    }

    /// A snapshot of the per-item moving loop (spec §6.5), `nil` outside `cleaning`.
    struct CleaningProgress: Equatable, Sendable {
        let attemptedCount: Int
        let totalCount: Int
        let currentPath: String?
    }

    enum ViewMode: String, CaseIterable, Hashable {
        case tree = "By Folder"
        case category = "By Type"
    }

    struct ScanLocation: Identifiable {
        let url: URL
        let name: String

        var id: URL { url }
    }

    /// One rectangle of the current level's treemap. Folders and files come from the
    /// scan tree; By Type cells aggregate by category; the "N smaller items" cell
    /// merges everything below the spec's 0.4 % draw threshold (§5.5).
    struct DisplayItem: Identifiable, Equatable {
        let id: Int32
        let label: String
        let path: String?
        let size: Int64
        var rect: CGRect
        let isDirectory: Bool
        let descendantCount: Int
        let lastModified: Date?
        /// SF_DATALESS placeholder — shown with a "Cloud-only" badge, never cleanable.
        var isDataless: Bool = false
        /// Position in the level's size-descending order — the treemap1…8 ramp index
        /// (spec §5.5). By Type cells carry their `FileCategory` order instead, so a
        /// type keeps one colour across scans and the legend matches the map.
        var rampIndex: Int = 0
        /// The merged "N smaller items" cell — no path, never drillable, never cleanable.
        var isSmallerBucket: Bool = false
        /// A By Type aggregate — no path, so never cleanable either.
        var isCategory: Bool = false
        /// The By Type cell's category — it fixes the cell's hue (D9); `nil` for By Folder
        /// cells and the smaller-items bucket.
        var category: FileCategory?
    }

    /// Spec §5.5: items below 0.4 % of the scanned total merge into one cell.
    static let smallerItemsFraction: Double = 0.004
    /// The merged cell's id — far outside the category id range (−1…−8) and the tree's
    /// non-negative ids, so it can never collide.
    static let smallerBucketID: Int32 = -1_000_001

    // MARK: - Stored state

    var rootPath: String
    private(set) var phase: Phase = .idle
    let progressTracker = ScanProgressTracker()
    var viewMode: ViewMode = .tree {
        didSet { selectedItem = nil }
    }
    private(set) var selectedItem: DisplayItem?
    /// Per-item failures of the last clean, surfaced on Done (F4) — never dropped.
    private(set) var lastFailedItems: [CleanResult.FailedItem] = []
    /// Whether the completed scan found anything (D5). A results-over-empty state after a
    /// clean means *this session* emptied the folder — a different truth from a folder that
    /// scanned empty, and the copy must not conflate them.
    private(set) var scanFoundItems = false
    /// Real per-item moving progress (N5, §6.5); `nil` outside `cleaning`.
    private(set) var cleaningProgress: CleaningProgress?
    /// A one-line notice for the results screen (shown as a banner), e.g. the scan-id
    /// gate's "The map changed — choose items again." `nil` when there is nothing to say.
    private(set) var notice: String?

    /// Identifies the scan the map currently shows; replaced at the end of every
    /// successful `performScan` and by `noteMapChanged()`. The cart belongs to exactly
    /// one scan (`cartScanID`), and `clean(checkedIDs:)` refuses a cart from another.
    private(set) var currentScanID = UUID()
    /// The scan the cart's items were chosen on; `nil` while the cart is empty.
    private var cartScanID: UUID?

    /// The gate's user-facing copy.
    static let mapChangedNotice = "The map changed — choose items again."
    /// The scan root's mtime (ns) captured when the scan completed (spec §Track C);
    /// `nil` when it could not be read, and staleness then never claims stale.
    private var scannedAtRootMtimeNs: Int64?
    /// The root folder changed after the scan — the map's numbers may be out of date.
    /// Informational only (the lightweight #7): the badge never blocks a clean, and
    /// the per-item safety path never depends on it. After a live update the map is
    /// current again, so the baseline is re-captured and the badge clears.
    private(set) var isMapStale = false

    // MARK: - Live-update state (full #7: FSEvents → partial rescan)

    /// Directory path → node index for the current tree (root at 0). The live
    /// update uses it to coalesce events to known subtrees and to remap the
    /// breadcrumb after a rebuild.
    private var directoryIndexByPath: [String: Int32] = [:]
    /// The scan root's `st_dev`, captured when the scan completed — the device
    /// boundary every partial rescan must stay inside. `nil` = unknown → live
    /// updates fail closed (no update at all).
    private var liveUpdateRootDeviceID: UInt64?
    /// The FSEvents watcher for the current root; `nil` while unwatched.
    private var eventWatcher: SpaceLensEventWatcher?
    /// Events that arrived while the map could not be updated (review/clean/done);
    /// flushed the moment the results screen is shown again.
    private var pendingLiveUpdatePaths: Set<String> = []
    /// The in-flight partial rescan (one at a time; later events queue in `pending`).
    private var liveUpdateTask: Task<Void, Never>?
    private let liveUpdater = SpaceLensLiveUpdater()
    /// Identifies the watcher generation. A stale watcher's in-flight batch
    /// (delivered after a new scan reset the map) is dropped instead of being
    /// applied to the new map. Live updates themselves do NOT bump it — only
    /// scan lifecycle changes do.
    private var liveWatcherGeneration = UUID()
    /// Whether the current root may be watched. Opt-in: the app layer passes the
    /// gate — Dev builds watch every root, the MAS build only a path whose
    /// security-scoped bookmark is held (in the sandbox, anything else would
    /// silently deliver no events). The default is off so the map falls back to
    /// the staleness badge unless watching was explicitly enabled.
    private let canWatchRoot: @MainActor (String) -> Bool

    private var tree: ArenaTree?
    private var flatItems: [ScanItem] = []
    /// Top-most paths already moved to the Trash this session. The tree is immutable
    /// here (CleanCore/TreemapKit are read-only), so every level rebuild filters it.
    private var removedRoots: [String] = []
    /// The scanned entry per path, with its stat identity — what `scanItem(for:)` carries
    /// into the cart so delete-time revalidation has something to compare. First entry
    /// per path wins.
    private var scannedItemsByPath: [String: ScanItem] = [:]
    private var currentRootIndex: Int32 = 0
    private var breadcrumb: [Int32] = []
    private var scanTask: Task<Void, Never>?
    private let cleaner = DefaultCleaner()
    private let progressiveCleaner = ProgressiveCleaner()
    private let cleanupPolicy = SpaceLensCleanupPolicy()
    private let stalenessChecker = ScanStalenessChecker()
    private var selectedItemsByPath: [String: ScanItem] = [:]
    private var categoryTotals: [(FileCategory, Int64)] = []

    #if DEBUG
    /// Fixture-only flag: real external volumes never appear over fixture data.
    private var showsFixtureVolumesOnly = false
    #endif

    private struct LayoutCacheKey: Equatable {
        let rootIndex: Int32
        let viewMode: ViewMode
        let containerSize: CGSize
    }
    private var layoutCacheKey: LayoutCacheKey?
    private var layoutCacheResult: [DisplayItem] = []

    /// MAS builds pass a closure that persists the chosen folder as a
    /// security-scoped bookmark so it can be offered again on relaunch.
    private let persistSelection: (@MainActor (URL) -> Void)?

    init(rootPath: String = NSHomeDirectory(),
         persistSelection: (@MainActor (URL) -> Void)? = nil,
         canWatchRoot: @escaping @MainActor (String) -> Bool = { _ in false }) {
        self.rootPath = (rootPath as NSString).standardizingPath
        self.persistSelection = persistSelection
        self.canWatchRoot = canWatchRoot
    }

    // MARK: - Lifecycle mapping (pattern step 3)

    /// The pure mapping the shared frame renders from. `results` over an empty folder
    /// is `empty` (F3) — a folder the engine could not open at all is `.failed`, so it
    /// can never look like "nothing found".
    var lifecycle: LifecycleState {
        switch phase {
        case .idle: .start
        case .scanning: .scanning
        case .results: flatItems.isEmpty ? .empty : .results
        case .review: .review
        case .cleaning: .cleaning
        case .done: .done
        case .failed: .error
        }
    }

    /// True while files are moving — the re-entrancy guard's input.
    var isCleaning: Bool {
        if case .cleaning = phase { return true }
        return false
    }

    /// Whether live updates currently watch the map's root. Internal so tests and
    /// the sandbox gate can observe it; `false` never changes any other behavior —
    /// the map just falls back to the staleness badge.
    var isWatchingLiveChanges: Bool { eventWatcher != nil }

    // MARK: - Derived state (real values only)

    var breadcrumbLabels: [String] {
        guard let tree else { return [] }
        return breadcrumb.map { tree.pathComponent(of: $0) }
    }

    /// The count the toolbar subtitle shows: "Scanned N items in «root»" (§6.4).
    /// Items the session already moved are gone from it, so Back to Map stays true.
    var scannedItemCount: Int { flatItems.count }

    /// The scanned root's folder name, as the copy quotes it.
    var rootName: String { (rootPath as NSString).lastPathComponent }

    /// D5: `.empty` because everything the scan found was moved this session. The state
    /// looks like a scanned-empty folder, but the scan did find items — the copy says so.
    var isCleanedEmpty: Bool {
        phase == .results && flatItems.isEmpty && scanFoundItems
    }

    var isHomeRoot: Bool {
        rootPath == (NSHomeDirectory() as NSString).standardizingPath
    }

    /// The type totals behind the By Type map and its legend, size-descending.
    var categoryLegend: [(category: FileCategory, bytes: Int64)] {
        categoryTotals.sorted { $0.1 > $1.1 }
    }

    var externalVolumes: [ScanLocation] {
        #if DEBUG
        if showsFixtureVolumesOnly { return [] }
        #endif
        return FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [
                .volumeNameKey, .volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsInternalKey,
            ],
            options: [.skipHiddenVolumes]
        )?
        .compactMap { url in
            let values = try? url.resourceValues(
                forKeys: [.volumeNameKey, .volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsInternalKey])
            // D8: local && (removable || !internal) — the filter owns the rule; a missing
            // flag excludes the volume (fail closed).
            let flags = ExternalVolumeFilter.Flags(
                isLocal: values?.volumeIsLocal,
                isRemovable: values?.volumeIsRemovable,
                isInternal: values?.volumeIsInternal)
            guard ExternalVolumeFilter.includes(flags) else { return nil }
            return ScanLocation(url: url, name: values?.volumeName ?? url.lastPathComponent)
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } ?? []
    }

    var selectedPaths: Set<String> { Set(selectedItemsByPath.keys) }

    /// The cart: policy-normalized so it holds each removable subtree once — only the
    /// top-most selected item of a chain (the engine's `normalizedSelection`).
    var cleanupItems: [ScanItem] {
        cleanupPolicy.normalizedSelection(from: Array(selectedItemsByPath.values), scanRootPath: rootPath)
    }

    var totalSelectedBytes: Int64 {
        cleanupItems.reduce(0) { $0 + $1.size }
    }

    var selectedItemEligibility: SpaceLensCleanupEligibility? {
        #if DEBUG
        // Fixture data never touches the real file system — the policy's writable
        // check would read it, so fixture selections present as eligible (the
        // prototype's interactive results state).
        if showsFixtureVolumesOnly { return .eligible }
        #endif
        guard let selectedItem, let item = scanItem(for: selectedItem) else { return nil }
        return cleanupPolicy.eligibility(for: item, scanRootPath: rootPath)
    }

    var isSelectedItemInCleanup: Bool {
        guard let path = selectedItem?.path else { return false }
        return selectedItemsByPath[path] != nil
    }

    /// The current level's total, for the inspector's fallback detail.
    var levelTotalBytes: Int64 {
        switch viewMode {
        case .tree:
            guard let tree else { return 0 }
            return tree.nodes[Int(currentRootIndex)].size
        case .category:
            return categoryTotals.reduce(0) { $0 + $1.1 }
        }
    }

    // MARK: - Source selection (the start screen)

    func selectHomeFolder() {
        selectLocation(at: NSHomeDirectory())
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a folder to map"
        panel.prompt = "Scan Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let url = panel.url else { return }
        #if MAS_BUILD
        // Keep the NSOpenPanel grant across launches (bookmark) and hold the
        // security scope for the session so scan and clean keep working.
        persistSelection?(url)
        #endif
        selectLocation(at: url.path)
    }

    func selectVolume(at url: URL) {
        selectLocation(at: url.path)
    }

    // MARK: - Scan

    /// `false` when a scan or clean is already running (PR 3 re-entrancy guard).
    @discardableResult
    func startScan() -> Bool {
        guard phase != .scanning, !isCleaning else { return false }
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            await self?.performScan()
        }
        return true
    }

    /// F2: Stop returns to `start` and discards partial results — including the
    /// previous scan's, which would otherwise look like this scan's outcome.
    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        guard phase == .scanning else { return }
        resetScanState()
        phase = .idle
    }

    func scanAgain() {
        resetScanState()
        startScan()
    }

    // MARK: - Map interaction

    func handleTap(on item: DisplayItem) {
        selectedItem = item
    }

    func clearSelectedItem() {
        selectedItem = nil
    }

    /// Click selects (§5.5); double-click drills into a folder.
    func drillIn(on item: DisplayItem) {
        guard item.isDirectory, !item.isSmallerBucket, item.path != nil else { return }
        currentRootIndex = item.id
        breadcrumb.append(item.id)
        selectedItem = nil
    }

    func drillIntoSelectedItem() {
        guard let selectedItem else { return }
        drillIn(on: selectedItem)
    }

    func zoomOut(to breadcrumbIndex: Int) {
        guard breadcrumb.indices.contains(breadcrumbIndex) else { return }
        breadcrumb = Array(breadcrumb.prefix(breadcrumbIndex + 1))
        currentRootIndex = breadcrumb.last ?? 0
        selectedItem = nil
        layoutCacheKey = nil
    }

    // MARK: - Cleanup cart (nothing is pre-selected; §5.5)

    /// The top-level Library folder of the scanned root (§5.5): it holds settings and
    /// data apps need, so the inspector offers no cleanup action for it and the cart
    /// refuses it. Its *contents* are not covered — Junk & Cache and Uninstaller own
    /// the files inside Library.
    static func isProtectedLocation(_ path: String, scanRootPath: String) -> Bool {
        path == (scanRootPath as NSString).appendingPathComponent("Library")
    }

    func toggleSelectedItemCleanup() {
        guard let selectedItem,
              let item = scanItem(for: selectedItem),
              !Self.isProtectedLocation(item.path, scanRootPath: rootPath),
              case .eligible = cleanupPolicy.eligibility(for: item, scanRootPath: rootPath)
        else { return }

        notice = nil
        // A cart belongs to one scan: items chosen on an older map are dropped rather
        // than quietly re-stamped as belonging to this one.
        if cartScanID != currentScanID {
            selectedItemsByPath = [:]
            cartScanID = nil
        }
        if selectedItemsByPath[item.path] == nil {
            if selectedItemsByPath.isEmpty { cartScanID = currentScanID }
            selectedItemsByPath[item.path] = item
        } else {
            selectedItemsByPath[item.path] = nil
            if selectedItemsByPath.isEmpty { cartScanID = nil }
        }
    }

    /// The map no longer matches what the cart was chosen on (e.g. a partial rescan):
    /// gives it a new scan id, so `clean(checkedIDs:)` refuses any older cart.
    func noteMapChanged() {
        currentScanID = UUID()
    }

    // MARK: - Empty and Done copy (D5 / D6 — honest in every state)

    /// D5: two different empty stories. A folder that scanned empty "has no files in it";
    /// a folder this session emptied says so — F3: the empty copy claims only what the
    /// scan found, never a coincidence of what the user just moved.
    static func emptyTitle(isCleanedEmpty: Bool, rootName: String) -> String {
        isCleanedEmpty ? "You moved everything out of “\(rootName)”" : "This folder is empty"
    }

    /// The empty state's supporting text, matched to `emptyTitle(isCleanedEmpty:rootName:)`.
    static func emptyText(isCleanedEmpty: Bool, rootPath: String) -> String {
        isCleanedEmpty
            ? "Nothing is left of what the scan found. Items you moved are in the Trash until you empty it."
            : "“\(rootPath)” has no files in it."
    }

    /// D6: when every move failed, the Done headline is the failure — "0 bytes moved to
    /// the Trash" is retired as a headline. The stat row keeps the honest 0 below it.
    static func doneTitle(movedBytes: Int64, movedCount: Int, failedCount: Int) -> String {
        movedCount == 0 && failedCount > 0
            ? "Nothing could be moved to the Trash"
            : "\(ByteFormatter.string(fromByteCount: movedBytes)) moved to the Trash"
    }

    /// The Done card's supporting line: all-failed says the items are still where they
    /// were (with each failure's reason below, F4); every other mix keeps the origin.
    static func doneSub(movedCount: Int, failedCount: Int, rootName: String) -> String {
        movedCount == 0 && failedCount > 0
            ? "The items are still where they were."
            : "From \(rootName)."
    }

    // MARK: - Review and confirmation (S1: nothing moves without one)

    /// Re-checks the root's mtime against the value captured at scan completion
    /// (spec §Track C). Called on entering `.review` and when the confirm sheet is
    /// built — the two moments the cart's numbers are about to be acted on. An
    /// unknown (nil capture, failed lstat) leaves the flag at "not known stale".
    private func refreshMapStaleness() {
        isMapStale = stalenessChecker.isStale(rootPath: rootPath, scannedAtRootMtimeNs: scannedAtRootMtimeNs)
    }

    func beginCleanupReview() {
        guard phase == .results, !cleanupItems.isEmpty else { return }
        notice = nil
        refreshMapStaleness()
        phase = .review
    }

    func cancelCleanupReview() {
        guard phase == .review else { return }
        phase = .results
        applyLiveUpdatesIfPossible()
    }

    /// The cleanup-list confirmation (§4.8, CF-3): the title's count and size are the
    /// cart's own numbers, computed once here. The checkboxes live in `ConfirmSheet`'s
    /// cleanup-list variant; what the user leaves checked is what moves.
    func cleanupConfirmation() -> ConfirmSheet.Model {
        refreshMapStaleness()
        let items = cleanupItems
        return ConfirmSheet.Model(
            variant: .cleanupList,
            count: items.count,
            sizeText: ConfirmItemList.sizeText(for: items.reduce(0) { $0 + $1.size }),
            items: items.map { item in
                ConfirmItem(id: item.path,
                            name: (item.path as NSString).lastPathComponent,
                            path: item.path,
                            size: item.size)
            },
            hue: Theme.Hue.spacelens,
            confirm: { [weak self] selection in
                self?.beginClean(checkedIDs: selection.itemIDs)
            },
            cancel: { [weak self] in self?.cancelCleanupReview() })
    }

    private func beginClean(checkedIDs: Set<String>) {
        Task { [weak self] in
            await self?.clean(checkedIDs: checkedIDs)
        }
    }

    // MARK: - Clean (§6.5: one `Cleaner.clean([item])` per item, real progress)

    /// Moves the checked cart items. Re-entrant calls are refused while a clean is in
    /// flight. Failures are counted and surfaced on Done (F4) — never folded into the
    /// moved figure, and the copy never says "reclaimed".
    @discardableResult
    func clean(checkedIDs: Set<String>) async -> Bool {
        guard !isCleaning else { return false }
        // Scan-id gate: a cart chosen on another scan's map is never moved. Back to the
        // map with the cart cleared and a notice — the user chooses again.
        if !selectedItemsByPath.isEmpty, cartScanID != currentScanID {
            selectedItemsByPath = [:]
            cartScanID = nil
            notice = Self.mapChangedNotice
            if phase == .review { phase = .results }
            return false
        }
        let cartPaths = Set(cleanupItems.map(\.path))
        let toClean = cleanupItems.filter { checkedIDs.contains($0.path) && cartPaths.contains($0.path) }
        guard !toClean.isEmpty else { return false }

        phase = .cleaning(selectedCount: toClean.count)
        cleaningProgress = CleaningProgress(attemptedCount: 0, totalCount: toClean.count, currentPath: nil)
        lastFailedItems = []

        let result = await progressiveCleaner.clean(toClean, using: cleaner) { [weak self] index, item in
            self?.cleaningProgress = CleaningProgress(attemptedCount: index + 1,
                                                       totalCount: toClean.count,
                                                       currentPath: item.path)
        }

        let succeededPaths = Set(result.succeeded.map(\.path))
        selectedItemsByPath = selectedItemsByPath.filter { !succeededPaths.contains($0.key) }
        if selectedItemsByPath.isEmpty { cartScanID = nil }
        applyRemovals(succeededPaths)
        cleaningProgress = nil
        lastFailedItems = result.failed
        phase = .done(movedBytes: result.reclaimedBytes,
                      movedCount: result.succeeded.count,
                      failedCount: result.failed.count)
        return true
    }

    /// N7: Back to Map — the map now shows what is really still on disk.
    func backToMap() {
        guard case .done = phase else { return }
        phase = .results
        applyLiveUpdatesIfPossible()
    }

    // MARK: - Layout (the treemap's level entries)

    /// The current level's cells with their layout rects, cached per (root, mode, size).
    func layoutRects(in containerRect: CGRect) -> [DisplayItem] {
        guard tree != nil, containerRect.width > 0, containerRect.height > 0 else { return [] }

        let cacheKey = LayoutCacheKey(rootIndex: currentRootIndex, viewMode: viewMode, containerSize: containerRect.size)
        if cacheKey == layoutCacheKey { return layoutCacheResult }

        var entries = levelEntries()
        if viewMode == .tree {
            entries = Self.mergingSmallerItems(entries)
        }
        let rects = SquarifiedTreemap.layout(values: entries.map { Double($0.size) }, in: containerRect)
        let result = zip(entries, rects).map { entry, rect -> DisplayItem in
            var item = entry
            item.rect = rect
            return item
        }

        layoutCacheKey = cacheKey
        layoutCacheResult = result
        return result
    }

    /// Pure merge (pattern step 3's testable core): everything below 0.4 % of the
    /// level total becomes one "N smaller items" cell carrying the real count and
    /// size (§5.5). Spec §5.5 words the threshold against the "scanned total"; that
    /// is read here as the total of the level on display, matching the prototype's
    /// `sum(nodes)` — the right reading when drilling down, where a whole-scan total
    /// would misclassify the level's own cells. The result stays size-descending.
    static func mergingSmallerItems(_ entries: [DisplayItem]) -> [DisplayItem] {
        let total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > 0 else { return entries }

        let big = entries.filter { Double($0.size) / Double(total) >= smallerItemsFraction }
        let small = entries.filter { Double($0.size) / Double(total) < smallerItemsFraction }
        guard !small.isEmpty else { return entries }

        let bucket = DisplayItem(
            id: smallerBucketID,
            label: "\(small.count) smaller item\(small.count == 1 ? "" : "s")",
            path: nil,
            size: small.reduce(0) { $0 + $1.size },
            rect: .zero,
            isDirectory: false,
            descendantCount: 0,
            lastModified: nil,
            isSmallerBucket: true)
        let merged = (big + [bucket]).sorted { $0.size > $1.size }
        return merged.enumerated().map { index, item in
            var updated = item
            updated.rampIndex = index
            return updated
        }
    }

    private func levelEntries() -> [DisplayItem] {
        switch viewMode {
        case .tree:
            guard let tree else { return [] }
            return tree.children(of: currentRootIndex)
                .map { index -> (path: String, item: DisplayItem) in
                    let node = tree.nodes[Int(index)]
                    let path = resolvedPath(of: index, in: tree)
                    let item = DisplayItem(
                        id: index,
                        label: tree.pathComponent(of: index),
                        path: path,
                        size: node.size,
                        rect: .zero,
                        isDirectory: node.kind == .directory,
                        descendantCount: node.kind == .directory ? tree.descendantCount(of: index) : 0,
                        lastModified: scannedItemsByPath[path]?.lastModified,
                        isDataless: node.isDataless)
                    return (path, item)
                }
                // Paths moved this session are gone from the map (Back to Map stays true).
                .filter { !isRemoved($0.path) }
                .map(\.item)
                .sorted { $0.size > $1.size }
                .enumerated()
                .map { index, item -> DisplayItem in
                    var updated = item
                    updated.rampIndex = index
                    return updated
                }

        case .category:
            return categoryLegend.enumerated().map { offset, pair -> DisplayItem in
                DisplayItem(
                    id: Int32(-(offset + 1)),
                    label: pair.category.rawValue,
                    path: nil,
                    size: pair.bytes,
                    rect: .zero,
                    isDirectory: false,
                    descendantCount: 0,
                    lastModified: nil,
                    rampIndex: FileCategory.allCases.firstIndex(of: pair.category) ?? offset,
                    isCategory: true,
                    category: pair.category)
            }
        }
    }

    // MARK: - Session removals (Back to Map stays honest)

    /// Drops moved paths from the scan state: the flat list, the type totals, the
    /// modified-date index and the layout cache. Level entries filter by `removedRoots`
    /// on rebuild, so a moved folder vanishes from the map without tree surgery.
    private func applyRemovals(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        removedRoots.append(contentsOf: paths.map { ($0 as NSString).standardizingPath })
        flatItems.removeAll { isRemoved($0.path) }
        categoryTotals = Self.categoryTotals(from: flatItems)
        scannedItemsByPath = scannedItemsByPath.filter { !isRemoved($0.key) }
        if let selected = selectedItem, let path = selected.path, isRemoved(path) {
            self.selectedItem = nil
        }
        layoutCacheKey = nil
    }

    private func isRemoved(_ path: String) -> Bool {
        guard !removedRoots.isEmpty else { return false }
        let standardized = (path as NSString).standardizingPath
        return removedRoots.contains { standardized == $0 || standardized.hasPrefix($0 + "/") }
    }

    private static func categoryTotals(from items: [ScanItem]) -> [(FileCategory, Int64)] {
        let totals = FileTypeAggregator.aggregate(items: items)
        return FileCategory.allCases.compactMap { category in
            guard let total = totals[category], total > 0 else { return nil }
            return (category, total)
        }
    }

    // MARK: - Private plumbing

    private func selectLocation(at path: String) {
        rootPath = (path as NSString).standardizingPath
        resetScanState()
        startScan()
    }

    private func resetScanState() {
        scanTask?.cancel()
        stopLiveUpdateWatcher()
        pendingLiveUpdatePaths = []
        liveUpdateTask?.cancel()
        liveUpdateTask = nil
        directoryIndexByPath = [:]
        liveUpdateRootDeviceID = nil
        tree = nil
        flatItems = []
        removedRoots = []
        scannedItemsByPath = [:]
        categoryTotals = []
        currentRootIndex = 0
        breadcrumb = []
        selectedItem = nil
        selectedItemsByPath = [:]
        cartScanID = nil
        notice = nil
        layoutCacheKey = nil
        layoutCacheResult = []
        lastFailedItems = []
        scanFoundItems = false
        scannedAtRootMtimeNs = nil
        isMapStale = false
        cleaningProgress = nil
        progressTracker.reset()
        phase = .idle
    }

    private func performScan() async {
        phase = .scanning
        lastFailedItems = []
        // A fresh full scan supersedes every staged event and any in-flight
        // partial rescan (startScan from .results does not pass through
        // resetScanState, so the clear cannot live there alone).
        pendingLiveUpdatePaths = []
        liveUpdateTask?.cancel()
        liveUpdateTask = nil
        let generation = progressTracker.start()

        // F5: the only scan failure the engine can really produce on a single root is
        // "could not open it" — the walker skips whatever else it cannot read, so an
        // unreadable root is told apart from a genuinely empty folder before scanning.
        guard FileManager.default.isReadableFile(atPath: rootPath) else {
            guard !Task.isCancelled else { return }
            phase = .failed(message: "SOS Cleaner couldn’t open this folder. Check that it exists and that you have permission to read it.")
            return
        }

        let scanner = DiskTreeScanner(rootPath: rootPath)
        let result = await scanner.buildTree(onProgress: { [weak self] progress in
            Task { @MainActor in self?.progressTracker.record(progress, generation: generation) }
        })
        guard !Task.isCancelled else { return }

        tree = result.tree
        flatItems = result.items
        scanFoundItems = !result.items.isEmpty
        removedRoots = []
        scannedItemsByPath = Self.index(result.items)
        currentRootIndex = 0
        breadcrumb = [0]
        categoryTotals = Self.categoryTotals(from: result.items)
        selectedItem = nil
        selectedItemsByPath = [:]
        cartScanID = nil
        notice = nil
        layoutCacheKey = nil
        // The map is complete: this is the scan every cart built on it belongs to.
        currentScanID = UUID()
        // Track C: capture the root's mtime now that the walk is done, so later
        // changes to the root folder itself are detectable by the staleness check.
        scannedAtRootMtimeNs = stalenessChecker.currentRootMtimeNs(rootPath: rootPath)
        isMapStale = false
        // Full #7: the completed scan is the live update's baseline — the
        // directory map, the root's device, and a fresh FSEvents watcher.
        directoryIndexByPath = result.directoryIndexByPath
        liveUpdateRootDeviceID = SpaceLensLiveUpdater.lstatDeviceID(rootPath)
        startLiveUpdateWatcher()
        // An empty folder lands here too: `lifecycle` maps zero items to `empty` (F3).
        phase = .results
    }

    // MARK: - Live updates (full #7: FSEvents → partial rescan)

    /// Starts (or restarts) the watcher for the current root. Fail closed in two
    /// ways: the caller's `canWatchRoot` gate (MAS: only bookmark-held paths), and
    /// the watcher's own `start()` result — an unstartable stream leaves the map
    /// on the staleness badge instead of pretending to watch.
    private func startLiveUpdateWatcher() {
        stopLiveUpdateWatcher()
        guard canWatchRoot(rootPath) else { return }
        liveWatcherGeneration = UUID()
        let generation = liveWatcherGeneration
        let watcher = SpaceLensEventWatcher(rootPath: rootPath) { [weak self] paths in
            Task { @MainActor [weak self] in
                self?.handleLiveEvents(paths, forGeneration: generation)
            }
        }
        if watcher.start() {
            eventWatcher = watcher
        }
    }

    private func stopLiveUpdateWatcher() {
        eventWatcher?.stop()
        eventWatcher = nil
    }

    /// The watcher's entry point (internal so view-model tests can drive a batch
    /// deterministically without waiting on FSEvents timing). Coalesced paths are
    /// staged and applied while the results screen is what the user sees.
    ///
    /// `forGeneration` is the watcher generation the batch came from; a batch
    /// from a watcher that a newer scan already replaced is dropped — its paths
    /// describe the previous map, not this one. Tests omit it to use the
    /// current generation.
    func handleLiveEvents(_ paths: [String], forGeneration generation: UUID? = nil) {
        let token = generation ?? liveWatcherGeneration
        guard token == liveWatcherGeneration else { return }
        let standardized = paths.map { ($0 as NSString).standardizingPath }
        pendingLiveUpdatePaths.formUnion(standardized)
        applyLiveUpdatesIfPossible()
    }

    /// Runs one partial rescan for everything staged, only while the results map
    /// is on screen. Events that arrive during a review/clean/done stay staged
    /// and flush when the map returns (Back to Map / dismiss review).
    private func applyLiveUpdatesIfPossible() {
        guard phase == .results, liveUpdateTask == nil, !pendingLiveUpdatePaths.isEmpty else { return }
        let changedPaths = pendingLiveUpdatePaths
        pendingLiveUpdatePaths = []
        liveUpdateTask = Task { [weak self] in
            await self?.runLiveUpdate(changedPaths: Array(changedPaths))
        }
    }

    private func runLiveUpdate(changedPaths: [String]) async {
        // The map was reset (a new scan started or the root changed): drop the
        // batch — its paths describe a map that no longer exists. A generation
        // check would race here, so the nil snapshot is the authoritative signal.
        guard let snapshot = flatItemsSnapshotForLiveUpdate() else {
            liveUpdateTask = nil
            return
        }
        guard phase == .results else {
            // The user left the results screen (review/clean/done): keep the
            // events staged; the next return to the map flushes them.
            liveUpdateTask = nil
            pendingLiveUpdatePaths.formUnion(changedPaths)
            return
        }

        let update = await liveUpdater.update(snapshot: snapshot, changedPaths: changedPaths)
        guard !Task.isCancelled else {
            liveUpdateTask = nil
            return
        }
        guard phase == .results else {
            // Phase moved while the partial rescan ran — same staging rule.
            liveUpdateTask = nil
            pendingLiveUpdatePaths.formUnion(changedPaths)
            return
        }
        // `nil` = nothing to apply (no usable roots, or the update itself failed
        // closed): the map keeps its previous state and the staleness badge
        // stays honest about it. The paths are not re-staged.
        guard let update else {
            liveUpdateTask = nil
            return
        }

        applyLiveUpdate(update)
        // Clear the slot *before* flushing: the flush's re-entrancy guard must
        // see this task finished, not still running.
        liveUpdateTask = nil
        // Events that arrived while this update ran start the next one.
        applyLiveUpdatesIfPossible()
    }

    /// The snapshot handed to the updater: exactly the map state a scan left,
    /// plus the tree's directory map and the root's device.
    private func flatItemsSnapshotForLiveUpdate() -> SpaceLensLiveUpdater.Snapshot? {
        guard tree != nil else { return nil }
        return SpaceLensLiveUpdater.Snapshot(
            rootPath: rootPath,
            rootDeviceID: liveUpdateRootDeviceID,
            items: flatItems,
            knownDirectoryPaths: Set(directoryIndexByPath.keys)
        )
    }

    /// Swaps in the rebuilt map. The old tree's node indices are invalid after
    /// this, so navigation is remapped by path (a level that no longer exists
    /// falls back to its deepest surviving ancestor), and the selection is
    /// dropped — its node identity belongs to the previous map.
    private func applyLiveUpdate(_ update: SpaceLensLiveUpdater.Update) {
        // Capture the current level's path *before* the tree is swapped: the
        // old tree's node indices become meaningless the moment it is replaced.
        let levelComponents = pathComponentsBelowRoot(for: currentRootIndex)

        tree = update.tree
        flatItems = update.items
        scannedItemsByPath = Self.index(update.items)
        directoryIndexByPath = update.directoryIndexByPath
        categoryTotals = Self.categoryTotals(from: update.items)
        selectedItem = nil

        remapBreadcrumb(toLevelComponents: levelComponents)

        // A generation boundary: the scan-id gate now refuses any cart chosen on
        // the previous map, and the notice says so only when a cart exists to
        // orphan (an empty cart has nothing to refuse).
        noteMapChanged()
        if !selectedItemsByPath.isEmpty {
            notice = Self.mapChangedNotice
        }

        // The map is current again: re-baseline the staleness badge so it reports
        // only changes *not yet* incorporated by a live update.
        scannedAtRootMtimeNs = stalenessChecker.currentRootMtimeNs(rootPath: rootPath)
        isMapStale = false
        layoutCacheKey = nil
    }

    /// The current level's path components below the scan root (the root's own
    /// name is not included — `breadcrumb` already seeds it as node 0).
    private func pathComponentsBelowRoot(for index: Int32) -> [String] {
        guard let tree else { return [] }
        var components: [String] = []
        var current = index
        while current != 0, current != ArenaTree.Node.noIndex {
            components.append(tree.pathComponent(of: current))
            current = tree.nodes[Int(current)].parentIndex
        }
        return components.reversed()
    }

    /// Rebuilds the breadcrumb against the new tree's directory map, keeping the
    /// shape `performScan` seeds ([root] + one node per drilled level): every
    /// level still on disk keeps its (new) index; the first missing level
    /// truncates the trail to its deepest surviving ancestor.
    private func remapBreadcrumb(toLevelComponents components: [String]) {
        var remapped: [Int32] = [0]
        var prefix = rootPath
        for component in components {
            let next = (prefix as NSString).appendingPathComponent(component)
            guard let index = directoryIndexByPath[next] else { break }
            remapped.append(index)
            prefix = next
        }
        breadcrumb = remapped
        currentRootIndex = remapped.last ?? 0
    }

    private func scanItem(for displayItem: DisplayItem) -> ScanItem? {
        guard let path = displayItem.path, !displayItem.isSmallerBucket, !displayItem.isCategory else { return nil }
        // The display cell only knows path/size/kind/date. The stat identity the scan
        // captured (dev/ino/mtime…) lives on the scanned entry — carry it over, or the
        // delete-time revalidation (`FileIdentityValidator`) would have nothing to
        // compare. The cell's `size` stays: a folder shows its tree total, not the
        // FTS entry's own size.
        let scanned = scannedItemsByPath[path]
        return ScanItem(
            path: path,
            size: displayItem.size,
            kind: scanned?.kind ?? (displayItem.isDirectory ? .directory : .file),
            lastAccessed: scanned?.lastAccessed,
            lastModified: displayItem.lastModified ?? scanned?.lastModified,
            deviceID: scanned?.deviceID,
            inode: scanned?.inode,
            linkCount: scanned?.linkCount,
            isDataless: scanned?.isDataless ?? displayItem.isDataless,
            mtimeNanoseconds: scanned?.mtimeNanoseconds
        )
    }

    /// First scanned entry per path.
    private static func index(_ items: [ScanItem]) -> [String: ScanItem] {
        var byPath: [String: ScanItem] = [:]
        byPath.reserveCapacity(items.count)
        for item in items where byPath[item.path] == nil {
            byPath[item.path] = item
        }
        return byPath
    }

    private func resolvedPath(of index: Int32, in tree: ArenaTree) -> String {
        guard index != 0 else { return rootPath }
        var components: [String] = []
        var current = index
        while current != 0 {
            components.append(tree.pathComponent(of: current))
            current = tree.nodes[Int(current)].parentIndex
        }
        return components.reversed().reduce(rootPath) { partial, component in
            (partial as NSString).appendingPathComponent(component)
        }
    }
}

// MARK: - Fixtures (pattern step 4; Debug builds only)

#if DEBUG
extension SpaceLensViewModel {
    /// Launch-hook half of the fixture convention: applies the state named by
    /// `SOSMAC_UITEST_SCREEN`/`SOSMAC_UITEST_STATE` when fixtures are on, and the
    /// snapshot script's `SOSMAC_UITEST_VIEW=type` switches the map to By Type.
    func loadFixtureFromLaunchHooks() {
        let hooks = UITestHooks.current
        guard hooks.fixtures, hooks.destination == .spaceLens,
              let raw = hooks.state, let state = LifecycleState(rawValue: raw) else { return }
        loadFixture(state)
        if ProcessInfo.processInfo.environment["SOSMAC_UITEST_VIEW"] == "type" {
            viewMode = .category
        }
    }

    /// Loads one of the eight lifecycle states from the fictional sample tree
    /// (`UITestFixtures.spaceLensRoot`, paths under `/Users/sample`). Never reads the
    /// real file system, and suppresses the real external-volume list in `start`.
    func loadFixture(_ state: LifecycleState) {
        switch state {
        case .start:
            resetScanState()
            rootPath = UITestFixtures.home
            showsFixtureVolumesOnly = true
            phase = .idle

        case .scanning:
            applyFixtureTree()
            phase = .scanning
            let generation = progressTracker.start()
            progressTracker.record(ScanProgress(itemsProcessed: 84_219, totalItems: nil),
                                   generation: generation)

        case .results:
            applyFixtureTree()
            // The prototype's results state renders with one selected cell, so the
            // inspector detail and the selection ring are visible in the snapshot.
            // A root-level cell — "Old Installers" lives one level down.
            selectFixtureItem(named: "Downloads")

        case .empty:
            applyFixtureTree(emptyFolder: true)
            phase = .results

        case .review:
            applyFixtureTree()
            addFixtureCart()
            phase = .review

        case .cleaning:
            applyFixtureTree()
            addFixtureCart()
            phase = .cleaning(selectedCount: selectedItemsByPath.count)
            cleaningProgress = CleaningProgress(
                attemptedCount: 1,
                totalCount: selectedItemsByPath.count,
                currentPath: selectedItemsByPath.keys.sorted().first)

        case .done:
            applyFixtureTree()
            // As if the cart had just been confirmed: real cart figures on the card.
            addFixtureCart()
            let moved = Array(selectedItemsByPath.values)
            selectedItemsByPath = [:]
            phase = .done(movedBytes: moved.reduce(0) { $0 + $1.size },
                          movedCount: moved.count,
                          failedCount: 0)

        case .error:
            resetScanState()
            rootPath = UITestFixtures.home
            showsFixtureVolumesOnly = true
            phase = .failed(message: "SOS Cleaner couldn’t open this folder. Check that it exists and that you have permission to read it.")
        }
    }

    private func applyFixtureTree(emptyFolder: Bool = false) {
        resetScanState()
        rootPath = UITestFixtures.home
        showsFixtureVolumesOnly = true

        var tree = ArenaTree()
        var items: [ScanItem] = []
        let rootName = (UITestFixtures.home as NSString).lastPathComponent
        // The root's total: its children's declared bytes (the fallback inspector and
        // the breadcrumb bar quote it; the prototype's own "~" total).
        let rootBytes = UITestFixtures.spaceLensRoot.children.reduce(Int64(0)) { $0 + $1.bytes }
        let rootIndex = tree.addNode(pathComponent: rootName, size: rootBytes, kind: .directory,
                                     parentIndex: ArenaTree.Node.noIndex)

        func add(_ node: UITestFixtures.LensNode, parent: Int32) {
            let kind: ScanItemKind = node.isDirectory ? .directory : .file
            // The prototype's own numbers, verbatim: directories carry their declared
            // total (the prototype's LENS sizes do not sum exactly either — it is
            // fictional snapshot data). No `recomputeDirectorySizes` here: the real
            // scanner's walk covers that path, and several fixture leaves (Library,
            // Documents…) have no children to sum.
            let index = tree.addNode(pathComponent: node.name,
                                     size: node.bytes,
                                     kind: kind,
                                     parentIndex: parent)
            items.append(ScanItem(path: node.path, size: node.bytes, kind: kind))
            for child in node.children {
                add(child, parent: index)
            }
        }

        if !emptyFolder {
            for child in UITestFixtures.spaceLensRoot.children {
                add(child, parent: rootIndex)
            }
        }

        self.tree = tree
        flatItems = items
        scannedItemsByPath = Self.index(items)
        scanFoundItems = !items.isEmpty
        currentRootIndex = rootIndex
        breadcrumb = [rootIndex]
        categoryTotals = Self.categoryTotals(from: items)
        selectedItem = nil
        selectedItemsByPath = [:]
        layoutCacheKey = nil
        phase = .results
    }

    private func selectFixtureItem(named name: String) {
        guard let items = layoutRects(in: CGRect(x: 0, y: 0, width: 1000, height: 600)).first(where: { $0.label == name }) else { return }
        selectedItem = items
    }

    /// The fixture cart: two top-most Downloads entries, as if the user had added
    /// them. `normalizedSelection` keeps descendant-free carts, so only top-most
    /// fixture paths belong here.
    private func addFixtureCart() {
        let downloads = UITestFixtures.spaceLensRoot.children.first { $0.name == "Downloads" }
        for node in downloads?.children ?? [] where ["Old Installers", "raw-footage-2026-09.zip"].contains(node.name) {
            selectedItemsByPath[node.path] = ScanItem(
                path: node.path,
                size: node.bytes,
                kind: node.isDirectory ? .directory : .file)
            cartScanID = currentScanID
        }
    }
}
#endif
