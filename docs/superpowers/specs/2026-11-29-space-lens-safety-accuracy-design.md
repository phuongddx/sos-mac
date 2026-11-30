# Space Lens safety & accuracy — design note

Date: 2026-11-29 · Base: `origin/main` (`4b7289d`) · Source: `space-lens-vs-sos-mac-comparison.md` §B (9 improvements)

Context: the comparison with the Rust `lens` CLI showed SOS Mac's Space Lens is behind on
**delete-time safety** (no revalidation between review and Trash), **size accuracy**
(logical size, hard links double-counted, no cloud-only awareness, no mount boundary)
and **data freshness** (full rescan only). This spec covers all 9 improvements as five
independently reviewable PRs (one shared foundation + four tracks), developed in
parallel from `origin/main`, merged in a prescribed order. Nothing here changes the
Trash-only rule: every delete still goes through the single `Cleaner.clean(_:)`
extension method.

## Non-goals

- No FSEvents live streaming or partial rescan (P2 #7 full variant) in this batch —
  it was deferred until after Track B lands; Track C ships only the lightweight
  "map is stale" badge. **Follow-up:** the deferral condition was met (Track B
  merged as #33), and the full variant landed afterwards as PR E
  (`feat/space-lens-fsevents`) — see the plan's "PR E" section: FSEvents watcher →
  coalescer → partial FTS_XDEV rescans → shared tree-builder rebuild, with the
  scan-id gate and per-item revalidation unchanged.
- No parallel scan (#9) implementation until Track D's profile numbers show the
  single-stream FTS walk is the actual bottleneck.
- No purgeable-space node, no typed exclusion reasons in the cart beyond the strings
  the existing eligibility API already returns, no exclude-in-selection model.
- No permanent delete path, no protocol requirement for `clean`, no
  `FileManager.removeItem` anywhere.

## PR / track layout and merge order

| PR | Branch | Cut from | Contents | Merge order |
|---|---|---|---|---|
| D0 | `docs/space-lens-safety-accuracy` | origin/main | this spec + impl plan (docs only) | any time |
| F0 | `feat/space-lens-stat-foundation` | origin/main | shared stat metadata (F, below) | **first of the code PRs** |
| A | `feat/space-lens-clean-safety` | F0 | #1 fingerprint revalidation, #2 descendant walk, #3 audit log, #8 scan-id gate | after F0 |
| B | `feat/space-lens-scan-accuracy` | F0 | #4 allocated size + hard-link dedup, #5 cloud-only/dataless, #6 FTS_XDEV | after F0 (parallel with A) |
| C | `feat/space-lens-stale-scan` | origin/main | #7 lightweight stale-map badge | any time (parallel) |
| D | `feat/space-lens-scan-profile` | origin/main | #9 profiling harness + measurements + decision | any time (parallel) |

A and B both change `ScanItem`/`FTSWrapper`/`cfts.h`; instead of letting them collide,
both build on the small F0 foundation that adds the stat fields exactly once. After F0
merges, GitHub retargets A and B to `main` automatically (stacked-PR behavior); if a
rebase is needed it is mechanical because the shared hunks are already in F0.

## F — Foundation: expose stat metadata (PR F0, prerequisite for A and B)

**What.** `CFTS/cfts.h` gains read-only accessors; `FTSWrapper` populates new optional
`ScanItem` fields. **Zero behavior change**: `size` stays logical, no `FTS_XDEV`, no
dedup — those are B's. `DiskTreeScanner`, Junk, Duplicates and every other FTS consumer
start carrying identity metadata, which is what A's safety checks and B's accuracy work
read.

New `cfts.h` accessors (all `static inline`, all null-safe on `fts_statp`):

```c
static inline uint64_t cfts_entry_dev(const FTSENT *ent) {
    return ent->fts_statp ? (uint64_t)ent->fts_statp->st_dev : 0;
}
static inline uint64_t cfts_entry_ino(const FTSENT *ent) {
    return ent->fts_statp ? (uint64_t)ent->fts_statp->st_ino : 0;
}
static inline uint32_t cfts_entry_nlink(const FTSENT *ent) {
    return ent->fts_statp ? (uint32_t)ent->fts_statp->st_nlink : 0;
}
static inline uint64_t cfts_entry_blocks(const FTSENT *ent) {
    return ent->fts_statp ? (uint64_t)ent->fts_statp->st_blocks : 0;
}
static inline uint32_t cfts_entry_flags(const FTSENT *ent) {
    return ent->fts_statp ? (uint32_t)ent->fts_statp->st_flags : 0;
}
static inline int64_t cfts_entry_mtime_ns(const FTSENT *ent) {
    if (!ent->fts_statp) return 0;
    return (int64_t)ent->fts_statp->st_mtimespec.tv_sec * 1000000000
         + (int64_t)ent->fts_statp->st_mtimespec.tv_nsec;
}
```

New `ScanItem` fields (all defaulted, so every existing initializer keeps compiling):

```swift
public let deviceID: UInt64?      // st_dev
public let inode: UInt64?         // st_ino
public let linkCount: UInt32?     // st_nlink
public let isDataless: Bool       // st_flags & SF_DATALESS (0x40000000)
public let mtimeNanoseconds: Int64? // st_mtimespec as ns since epoch
```

`FTSWrapper.walk` reads them per entry. `ino == 0` means "no stat data" (FTS already
skips `FTS_NS`), so populate `deviceID/inode/linkCount/mtimeNanoseconds` as `nil` and
`isDataless = false` in that case; otherwise fill all of them. `Date`-based
`lastModified` stays as-is (UI keeps rendering it); `mtimeNanoseconds` exists for exact
identity comparison only.

**Tests.** `FTSWrapperTests`: a real temp file yields `deviceID != nil`, `inode != nil`,
`linkCount == 1`, `mtimeNanoseconds != nil`, `isDataless == false`, and
`mtimeNanoseconds` matches `lastModified` within 1 ms.

**Rejected.** Capturing identity in a side table in `SpaceLensViewModel` (a second
full-tree `lstat` pass at scan end — doubles stat cost); making the fields non-optional
(breaks every non-FTS scanner that constructs `ScanItem` directly, e.g.
`AppUninstaller`, `ICloudLocalScanner`).

---

## Track A — delete-time safety (PR A: #1, #2, #3, #8)

### A1 — Fingerprint revalidation before every trash (#1)

- **Cause.** Eligibility is checked when the user *selects* an item; between review and
  confirm the file can be replaced, rewritten, or swapped for a symlink with the same
  path. `Cleaner.clean` then trashes whatever currently sits at that path.
- **Chosen fix.** A new `CleanCore` type `FileIdentityValidator` with one entry point:

  ```swift
  public struct FileIdentityValidator: Sendable {
      /// Returns nil when the item may proceed to Trash, or a user-facing
      /// rejection reason when the item on disk no longer matches the scan.
      public func rejectionReason(for item: ScanItem) -> String?
  }
  ```

  It `lstat`s `item.path` and, when the item carries identity fields
  (`deviceID`, `inode`, `mtimeNanoseconds`, `kind`), compares all four. Any mismatch or
  an `lstat` failure returns a reason ("This item changed since the scan and wasn't
  moved" style — final copy in the plan). `Cleaner.clean(_:)` calls it per item before
  `trashItem`; a rejection becomes a `CleanResult.FailedItem` — the batch continues.
  Items without identity fields (non-FTS scanners) skip revalidation: opt-in safety,
  no behavior change for them. `lstat` (not `stat`) matches `FTS_PHYSICAL` semantics —
  symlinks are never followed.
- **Data flow fix required.** `SpaceLensViewModel.scanItem(for:)` currently rebuilds a
  `ScanItem` from the display cell with only path/size/kind/lastModified, which would
  drop the identity fields. It must look the path up in `flatItems` and carry
  `deviceID/inode/linkCount/isDataless/mtimeNanoseconds` (and `kind`) from the scanned
  item while keeping the display cell's aggregate `size` (directories show the tree
  total in the cart, not the FTS entry size).
- **Rejected.** Revalidating in `ProgressiveCleaner` (misses every direct
  `cleaner.clean` call site); comparing only mtime (a replace can preserve it);
  comparing `size` (a same-size rewrite is still a different file — identity is
  dev/ino, exactly what lens uses).
- **Tests.** In `CleanerTrashTests` (CleanCore): (a) item with identity captured, file
  unchanged → still trashed; (b) file rewritten after capture (different content → new
  mtime/inode) → rejected, still on disk, reason recorded; (c) file deleted after
  capture → rejected with reason; (d) item without identity fields → old behavior.

### A2 — Descendant walk before trashing a folder (#2)

- **Cause.** For a directory unit, the scan-time snapshot says nothing about files
  created *after* the scan. A new iCloud dataless file, a new mount point, or an
  unreadable subfolder inside a selected folder would all be trashed sight-unseen.
- **Chosen fix.** Same `FileIdentityValidator` (or a sibling method
  `descendantRejectionReason(for:)`) walks the directory subtree with `FTSWrapper`
  immediately before the unit's `trashItem` call, and rejects the *whole unit* if any
  descendant: is dataless (`st_flags & SF_DATALESS` via the walker's stat), sits on a
  different `st_dev` than the unit's own device, or cannot be read (`lstat`/walk
  error). Reasons are user-facing ("A file inside this folder is cloud-only /
  on another volume / couldn't be checked"). Runs inside the existing per-item loop, so
  `ProgressiveCleaner`'s progress UI covers it with no new state. Applies only to
  `.directory` items that carry identity fields.
- **Rejected.** Checking descendants at selection time (the window between review and
  confirm is exactly what must be covered); walking with `FileManager.enumerator`
  (loses `st_flags`/`st_dev` without a second `stat` per entry; FTS already stats).
- **Tests.** Create a temp tree, capture a directory item, then add a nested file after
  capture → mtime of the directory changes, so A1 already rejects on the directory's
  own mtime; the descendant walk test instead targets the case A1 cannot see: a
  *new child inside an unchanged-mtime parent* is impossible on APFS (adding a child
  updates the parent mtime) — so the tested guarantees are (a) dataless child present
  at capture time → rejected (simulate via a stub walk seam rather than a real
  dataless file, which tests cannot create), (b) read-failure path rejects the unit,
  (c) clean tree → proceeds. The validator's walk seam is injectable for exactly this.

### A3 — Audit log for every clean (#3)

- **Chosen fix.** New `CleanCore` type `CleanAuditLog`:

  ```swift
  public struct CleanAuditLog: Sendable {
      public init(directory: URL? = nil) // nil → Application Support/SOS Mac (container under MAS)
      public func record(entry: Entry)   // appends one JSONL line, O_APPEND, thread-safe
  }
  ```

  One line per attempted item: `{"ts": <ISO8601>, "path": ..., "size": ..., "kind": ...,
  "ok": true|false, "error": ...?, "method": "trash"}`. The default directory is
  `FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)`
  + `"SOS Mac"` — inside the app container under the MAS sandbox, `~/Library/Application
  Support/SOS Mac/` in dev builds. Rotation: at > 5 MB the file becomes
  `clean-audit.1.jsonl` (one previous generation kept, replaced on the next rotation).
  `Cleaner.clean(_:)` records every item — success *and* failure (including A1/A2
  rejections, with the reason) — after the trash attempt. Paths only, never content;
  documented retention: two files, ≤ ~10 MB total, never leaves the device.
- **Rejected.** Logging in `ProgressiveCleaner` only (direct `clean` call sites would
  escape it); os_log (not a durable per-item audit; unifies with system logs);
  `~/Library/Logs` (outside the MAS container — unwriteable, exactly the trap the
  comparison called out).
- **Tests.** `CleanAuditLogTests` (injected temp dir): JSONL line shape, failure line
  carries `ok:false` + reason, appends don't clobber, rotation at threshold, concurrent
  appends keep every line. One `CleanerTrashTests` case asserts the default path file
  gains a line after a real clean and cleans up after itself.

### A8 — Scan-id gate for clean (#8)

- **Chosen fix.** `SpaceLensViewModel` owns a `currentScanID: UUID` set at the end of
  every successful `performScan`; the cleanup cart captures `cartScanID` when
  selection changes (i.e. the cart always belongs to one scan). `clean(checkedIDs:)`
  refuses to start when `cartScanID != currentScanID`, returns to `.results` and
  surfaces a banner ("The map changed — choose items again"). Today `scanAgain()`
  resets the cart, so the gate is a correctness assertion that becomes load-bearing
  with #7's future partial rescans (which will bump `currentScanID`).
- **Tests.** `SpaceLensViewModelTests`: cart built, `currentScanID` rotated (test seam),
  `clean` refuses (phase stays/becomes `.results`, nothing trashed); matching ids →
  proceeds.

---

## Track B — scan accuracy (PR B: #4, #5, #6)

### B4 — Allocated size + hard-link dedup (#4)

- **Cause.** `cfts_entry_size` returns `st_size` (logical). Totals overshoot what
  `du`/Finder-attributed usage reports, and every hard link of the same inode is
  counted at full size — `~/Library` (iOS backups, caches) can be double- or
  triple-counted.
- **Chosen fix.** `cfts_entry_size` returns `st_blocks * 512` (allocated, the `du`
  convention; APFS block-size rounding applies — a 100-byte file counts 4096). In
  `DiskTreeScanner.buildTree`, a `Set` of `(deviceID, inode)` (a `Hashable` tuple/struct)
  tracks seen *regular files*; the **first** occurrence carries its size, later
  occurrences contribute `0` to the tree and keep their real per-entry identity fields
  in the flat `items` array (the flat list still reports every link; only the
  aggregated total dedups). `ArenaTree.recomputeDirectorySizes` is untouched — it sums
  children. Modules sharing `FTSWrapper` (Junk, Duplicates) automatically report
  allocated sizes: that is the intended product behavior ("space actually occupied").
  DuplicateFinder grouping is unaffected in correctness: identical content ⇒ identical
  logical size ⇒ identical allocated size; different-size files that round to the same
  512-byte bucket group together but are split by the content hash as before.
- **Fixtures/tests to update.** `FTSWrapperTests.walkReportsAccurateFileSize` (4096
  payload → 4096 allocated, still passes; add a sub-512-byte case expecting the block
  quantum), `DiskTreeScannerTests` (100/50/25-byte files now aggregate to
  3 × 4096 = 12288 at the APFS quantum — assert against the device's real quantum via
  `stat` of the file rather than hardcoding 4096, or hardcode 4096 with a comment for
  APFS default), new hard-link tests (two links to one inode → tree total counts the
  file once; flat items keep both), and `ProgressiveCleanerTests` byte expectations
  if they depend on temp-file sizes at sub-quantum granularity (they use 4-byte
  strings → now 4096 each; update expectations). UI snapshot fixtures use synthetic
  numbers and do not change.
- **Rejected.** Deduping in `FTSWrapper` itself (the wrapper is a shared stream; dedup
  is a tree-aggregation policy, and Junk/Duplicates may want per-link behavior);
  counting every link (status quo — the overshoot the comparison measured).

### B5 — Cloud-only (dataless) items are flagged and not cleanable (#5)

- **Chosen fix.** Foundation already fills `isDataless`. `ArenaTree.Node` gains
  `isDataless: Bool` so treemap cells know it; `DiskTreeScanner` passes it through.
  `SpaceLensCleanupPolicy.eligibility` returns `.ineligible(reason: "This item is
  cloud-only — download it before moving it to the Trash.")` for dataless items
  (fail-closed: an iCloud placeholder trashed locally is not recoverable from Trash).
  Space Lens UI shows a small "Cloud-only" badge in the inspector and cart rows for
  dataless items (existing `BadgeView` component, no new styling). Size already reads
  as ≈0 naturally after B4 (dataless files have `st_blocks == 0`).
- **Tests.** Policy test: dataless item → ineligible with that reason; scanner test
  with an injectable stat seam (tests cannot create real SF_DATALESS files) or a
  unit test on the flag mapping; UI test hook if one already exists for inspector
  badges — otherwise snapshot-free logic tests only.
- **Rejected.** Excluding dataless files from the scan entirely (they are real map
  entries; only their cleanup is blocked).

### B6 — FTS_XDEV: do not cross mount boundaries (#6)

- **Chosen fix.** `FTSWrapper.walk` opens FTS with `FTS_PHYSICAL | FTS_NOCHDIR |
  FTS_XDEV`. A scan of one root stays on one device: nested/volume mounts under the
  root are reported as plain mount-point entries (not descended into), which also
  stops double-counting through firmlinks and hangs on slow network mounts.
- **Tests.** The options string is asserted via a test hook (`FTSWrapper` exposes its
  option constants — or the walk takes an injectable open function). A full behavioral
  test would need a real mount; the plan records a manual QA step (mount a DMG under a
  test folder, scan, assert contents excluded) run once by the reviewer, not in CI.
- **Rejected.** Keeping cross-device descent (status quo: double counts and stalls);
  a per-call `crossDevice:` parameter (one semantics — a scan is one volume — belongs
  to every call; no caller wants the old behavior).

---

## Track C — lightweight stale-map detection (PR C: #7 light variant)

- **Chosen fix.** A small `CleanCore` type `ScanStalenessChecker` with
  `isStale(rootPath: String, scannedAtRootMtimeNs: Int64?) -> Bool`: it `lstat`s the
  root and compares `st_mtimespec` (ns) against the mtime captured when the scan
  completed (`SpaceLensViewModel.performScan` stores it). The ViewModel re-checks when
  entering `.review` and when the confirm sheet is built; a stale map shows an existing
  badge/caption: "The folder changed since the scan — numbers may be out of date."
  Informational only: A1/A2 still guard every delete per item. Known limitation,
  documented in code and here: a change deep in the tree does not touch the root's
  mtime, so the badge can miss it; per-item safety never depends on the badge.
- **Tests.** `SpaceLensViewModelTests` on a real temp tree: scan, touch the root (add
  a file), `beginCleanupReview` → stale flag set; untouched tree → not stale.
- **Rejected.** FSEvents streaming now (the full #7 variant — needs mutable tree
  updates and a generation model; explicitly deferred); blocking clean on staleness
  (A1/A2 are the hard gate; the badge is honesty about numbers).

---

## Track D — profile the single-stream scan (#9, measurement only)

- **Chosen fix.** An env-gated Swift Testing case
  (`SpaceLensScanProfileTests`, skipped unless `SOS_LENS_PROFILE_ROOT` is set) that
  runs `FTSWrapper.walk` and `DiskTreeScanner.buildTree` over a given root and prints
  items, wall time, items/s for (a) walk alone, (b) full tree build. The worker runs
  it on this machine (M3 Pro) against `/System` (read-only, no TCC prompts, large) and
  a synthetic ~100k-file tree, and records the numbers in
  `docs/superpowers/specs/2026-11-29-space-lens-scan-profile-results.md` with a
  decision.
- **Decision rule.** Implement parallel scanning **only if** the walk phase alone
  exceeds ~5 s per 500k items on this machine AND a two-task experiment shows ≥ 1.5×
  speedup on the same tree. Otherwise: record numbers, close #9 as
  "not now — FTS single-stream is not the bottleneck at these rates", with the
  measurements as the evidence.
- **Tests.** The profile test itself is skipped in CI (env unset), so CI stays green
  and fast; the committed artifact is the numbers + decision.

---

## Safety rules that hold across every PR

1. `Cleaner.clean(_:)` remains the only delete path — an extension method, never a
   protocol requirement, always `FileManager.trashItem`. A and B add *checks and
   logging inside it*, never another route to removal.
2. Fail closed: identity unknown → no revalidation claim; stat unreadable → reject;
   dataless → ineligible; device mismatch → reject. No guessed values in the UI.
3. MAS sandbox: audit log and all state live in the container's Application Support;
   security-scoped bookmarks untouched; no new entitlements.
4. Every behavior change lands with Swift Testing coverage of the safety path (the
   rejection cases), not just the happy path.
5. `project.yml` is regenerated only when files under `App/` or `MenuBarHelper/`
   change; CleanCore files need no regeneration (local SPM package).
