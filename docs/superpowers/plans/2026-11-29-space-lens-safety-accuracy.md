# Space Lens safety & accuracy — implementation plan

Date: 2026-11-29 · Spec: `docs/superpowers/specs/2026-11-29-space-lens-safety-accuracy-design.md`

Six PRs, developed in parallel from `origin/main` (`4b7289d`) in separate git worktrees.
Read `CLAUDE.md` (repo root) before touching code — it is the project rulebook. Commit
style: Conventional Commits, imperative subjects. **Never attribute any AI agent in
commits or PRs** (no Co-Authored-By, no "Generated with …", no session links). Do not
merge anything — Phương merges, in the order below.

## Merge order

1. **F0** `feat/space-lens-stat-foundation` — shared stat metadata (blocks A & B).
2. **A** `feat/space-lens-clean-safety` and **B** `feat/space-lens-scan-accuracy` —
   both stack on F0, merge after it, in either order (second one rebases if needed).
3. **D0** docs, **C** stale-scan, **D** scan-profile — independent of F0/A/B, merge
   any time.

## Worktrees (all under /Users/ddphuong/Projects/next-labs/)

| Worktree | Branch | Base | Worker |
|---|---|---|---|
| sos-mac-lens-docs | docs/space-lens-safety-accuracy | origin/main | SOS Mac (this plan) |
| sos-mac-lens-foundation | feat/space-lens-stat-foundation | origin/main | SOS Mac |
| sos-mac-lens-a | feat/space-lens-clean-safety | F0 branch | Worker-S1 |
| sos-mac-lens-b | feat/space-lens-scan-accuracy | F0 branch | Worker-S2 |
| sos-mac-lens-c | feat/space-lens-stale-scan | origin/main | Worker-G1 |
| sos-mac-lens-d | feat/space-lens-scan-profile | origin/main | Worker-G2 |

Verification every code PR runs before reporting done (from its worktree root):

```bash
xcodebuild build -scheme SOSMac -configuration Debug -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" -quiet
cd Packages/CleanCore && swift test
cd .. && xcodebuild test -scheme SOSMac -configuration Debug -destination 'platform=macOS' \
  -only-testing:SOSMacTests CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" -quiet
```

Run `xcodegen generate` first only if the PR adds/removes files under `App/` or
`MenuBarHelper/` (CleanCore/TreemapKit are SPM packages — no regeneration needed).
CI (`.github/workflows/ci.yml`) additionally builds the MAS scheme and checks the
sandbox entitlement.

---

## PR F0 — stat metadata foundation (SOS Mac, done before fan-out)

Files:

1. `Packages/CleanCore/Sources/CFTS/include/cfts.h` — add the six accessors exactly as
   written in spec §F (`cfts_entry_dev/ino/nlink/blocks/flags/mtime_ns`).
2. `Packages/CleanCore/Sources/CleanCore/Models/ScanItem.swift` — add
   `deviceID: UInt64?`, `inode: UInt64?`, `linkCount: UInt32?`, `isDataless: Bool`,
   `mtimeNanoseconds: Int64?` (all defaulted; doc comments per spec).
3. `Packages/CleanCore/Sources/CleanCore/FileSystem/FTSWrapper.swift` — populate the
   fields per entry; `ino == 0` → nils + `isDataless = false`.
4. `Packages/CleanCore/Tests/CleanCoreTests/FTSWrapperTests.swift` — new test per spec
   (identity populated, mtimeNs ↔ lastModified agreement).

Done when: build + CleanCore tests green; no behavior change (size stays `st_size`,
no FTS_XDEV).

## PR A — clean-path safety (Worker-S1): #1 #2 #3 #8

Worktree `/Users/ddphuong/Projects/next-labs/sos-mac-lens-a`, branch
`feat/space-lens-clean-safety` (already contains F0's commits).

Files:

1. **New** `Packages/CleanCore/Sources/CleanCore/FileSystem/FileIdentityValidator.swift`
   — `FileIdentityValidator: Sendable` per spec §A1, plus the descendant-walk check
   (§A2). Constructor takes an injectable `walk` closure (default
   `FTSWrapper.walk`) so tests can feed synthetic trees; both methods return
   `String?` reasons. Copy rules: `lstat`, compare `dev/ino/kind/mtime_ns`; folder
   units additionally re-walk descendants for dataless / other-device / unreadable.
2. `Packages/CleanCore/Sources/CleanCore/Cleaner.swift` — inside the one extension
   method: per item, (1) ask the validator, rejection → record failed item +
   audit `ok:false` with reason, skip trash; (2) `trashItem` as today; (3) audit every
   attempt via `CleanAuditLog()`. **Do not** turn `clean` into a protocol requirement
   and do not add any second delete path.
3. **New** `Packages/CleanCore/Sources/CleanCore/FileSystem/CleanAuditLog.swift` —
   JSONL writer per spec §A3 (`ts/path/size/kind/ok/error?/method:"trash"`,
   O_APPEND + lock, 5 MB rotation keeping one `.1` file, default dir
   Application Support/SOS Mac, injectable directory).
4. `App/Features/SpaceLens/SpaceLensViewModel.swift` —
   `scanItem(for:)` looks the path up in `flatItems` and carries identity fields (keep
   display size); add `currentScanID`/`cartScanID` + the §A8 gate in
   `clean(checkedIDs:)`; failure reasons flow through the existing Done-state failed
   items list (no new UI states).
5. Tests:
   - `Packages/CleanCore/Tests/CleanCoreTests/CleanerTrashTests.swift` — the four §A1
     cases + one §A3 default-path integration case (cleans up its line).
   - **New** `Packages/CleanCore/Tests/CleanCoreTests/FileIdentityValidatorTests.swift`
     — §A1 + §A2 cases incl. stubbed-walk dataless/read-failure rejection, clean tree
     proceeds.
   - **New** `Packages/CleanCore/Tests/CleanCoreTests/CleanAuditLogTests.swift` — line
     shape, failure entry, rotation, concurrent appends.
   - `SOSMacTests/SpaceLensViewModelTests.swift` — §A8 gate test (seam: rotate
     `currentScanID` after building the cart) + identity fields survive
     `scanItem(for:)`.
6. Copy strings (final): rejection reason "This item changed since the scan and wasn't
   moved to the Trash."; dataless descendant "A file inside this folder is cloud-only,
   so the folder wasn't moved."; unreadable descendant "A file inside this folder
   couldn't be checked, so the folder wasn't moved."; scan-id banner "The map changed —
   choose items again."

Done when: full verification block green; every rejection case fails closed (nothing
trashed) with a recorded reason.

## PR B — scan accuracy (Worker-S2): #4 #5 #6

Worktree `/Users/ddphuong/Projects/next-labs/sos-mac-lens-b`, branch
`feat/space-lens-scan-accuracy` (already contains F0's commits).

Files:

1. `Packages/CleanCore/Sources/CFTS/include/cfts.h` — `cfts_entry_size` returns
   `st_blocks * 512` (keep the null-safe guard).
2. `Packages/CleanCore/Sources/CleanCore/FileSystem/FTSWrapper.swift` — open with
   `FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV`.
3. `Packages/CleanCore/Sources/CleanCore/SpaceLens/DiskTreeScanner.swift` — seen-set
   of `(deviceID, inode)` for regular files; first occurrence keeps its size, later
   occurrences contribute 0 to the tree (flat items unchanged apart from size
   semantics); pass `isDataless` into tree nodes.
4. `Packages/CleanCore/Sources/CleanCore/SpaceLens/ArenaTree.swift` — `Node.isDataless`
   (default false) threaded through `addNode`.
5. `Packages/CleanCore/Sources/CleanCore/SpaceLens/SpaceLensCleanupPolicy.swift` —
   dataless → ineligible with the §B5 reason.
6. `App/Features/SpaceLens/SpaceLensViewModel.swift` + inspector/cart row view —
   "Cloud-only" badge using the existing `BadgeView` (DesignSystem only, no new
   styling). Cart rows for dataless items are ineligible (policy already enforces).
7. Tests (update + new):
   - `FTSWrapperTests` — sub-512-byte file reports the 512 quantum; XDEV options
     asserted.
   - `DiskTreeScannerTests` — allocated aggregation (assert via the real stat quantum
     or 4096 with an APFS comment); hard-link dedup: two links, tree counts once;
     dataless flag mapped (injectable seam if needed).
   - `SpaceLensCleanupPolicyTests` — dataless ineligible.
   - `ProgressiveCleanerTests` — byte expectations updated for the quantum (4-byte
     files → 4096 each).
   - Any CleanCore test with hardcoded logical sizes on real temp files gets the
     allocated value.
8. Manual QA (once, by the reviewer — note the result in the PR body): mount a small
   DMG under a temp folder, scan it, confirm the mount's contents are excluded.

Done when: full verification block green; `du -sk` of a temp tree with hard links
matches the scanner's root total (add this as an explicit test when creatable without
root).

## PR C — stale-map badge (Worker-G1): #7 light

Worktree `/Users/ddphuong/Projects/next-labs/sos-mac-lens-c`, branch
`feat/space-lens-stale-scan` (from origin/main, independent).

Files:

1. **New** `Packages/CleanCore/Sources/CleanCore/SpaceLens/ScanStalenessChecker.swift`
   — `isStale(rootPath:scannedAtRootMtimeNs:) -> Bool` via `lstat` (nil mtime → false,
   fail-closed honest: unknown is "not known stale", documented).
2. `App/Features/SpaceLens/SpaceLensViewModel.swift` — capture root mtime (ns) at scan
   completion; expose `isMapStale`; re-check in `beginCleanupReview()` and when
   building `cleanupConfirmation()`.
3. Inspector/review caption view — existing badge/caption components only; copy:
   "The folder changed since the scan — numbers may be out of date."
4. Tests: `SOSMacTests/SpaceLensViewModelTests` — stale after adding a file to the
   root post-scan; not stale on untouched tree; badge never blocks clean.

Done when: full verification block green (no new App files → `xcodegen generate` not
needed if only existing files change; run it if a new App file is unavoidable).

## PR D — scan profile (Worker-G2): #9 measurement + decision

Worktree `/Users/ddphuong/Projects/next-labs/sos-mac-lens-d`, branch
`feat/space-lens-scan-profile` (from origin/main, independent).

Files:

1. **New** `Packages/CleanCore/Tests/CleanCoreTests/SpaceLensScanProfileTests.swift` —
   env-gated (`SOS_LENS_PROFILE_ROOT`, skip otherwise); measures (a) `FTSWrapper.walk`
   alone, (b) `buildTree` end-to-end; prints items / wall seconds / items-per-second
   for both. No production code changes.
2. **New** `docs/superpowers/specs/2026-11-29-space-lens-scan-profile-results.md` —
   method, machine (Apple M3 Pro, macOS 27), the measured numbers (run against
   `/System` and a synthetic ≥100k-file tree in /tmp), and the §Track-D decision.
3. If (and only if) the decision rule says implement: stop and report the numbers
   first — the implementation is a follow-up decision for Phương, not part of this PR.

Done when: numbers recorded, decision written, CleanCore tests still green with the
profile test skipped by default (CI unchanged).

## PR E — FSEvents live update (full #7, after Track B): partial rescan

The spec deferred the full variant "until after Track B lands"; Track B (#33) and
Track C (#34) are on `main`, so this PR implements it. Branch
`feat/space-lens-fsevents` from `origin/main`.

Design (the mutable-tree/generation model the spec called out):

1. **New** `Packages/CleanCore/Sources/CleanCore/SpaceLens/SpaceLensEventWatcher.swift`
   — FSEvents wrapper (`kFSEventStreamCreateFlagFileEvents`, latency-window
   coalescing, serial-queue delivery, fail-closed `start()`). `@unchecked Sendable`
   justified by queue-confined state; C callback holds the watcher unretained and
   `deinit` invalidates first.
2. **New** `…/SpaceLensEventCoalescer.swift` — pure: changed paths → deepest *known*
   directory at-or-above (covers file writes, creations, deletions, renames and
   brand-new chains without parsing event flags), overlapping roots collapse to the
   top-most; paths outside the scan root are dropped.
3. **New** `…/SpaceLensItemMerger.swift` — pure: swap each re-walked subtree's flat
   items for the new ones (empty = the subtree is gone), always returned
   parents-first.
4. **New** `…/SpaceLensTreeBuilder.swift` — the tree-construction loop extracted
   from `DiskTreeScanner.buildTree` (root node, parent lookup, scan-wide hard-link
   dedup, size recompute) plus a directory-path → node-index map. A partial rebuild
   goes through the exact same path as a full scan.
5. **New** `…/SpaceLensLiveUpdater.swift` — one update: coalesce → device filter →
   partial `FTS_XDEV` walks → merge → rebuild. Mount boundary: a subtree root whose
   lstat device differs from the scan root's (a mount that replaced it) is skipped;
   an unlstatable root is gone/unreadable and is removed, matching full-rescan
   truth. Snapshot without a root device → no update (fail closed).
6. `DiskTreeScanner.buildTree` now delegates tree construction to the builder and
   returns the directory map; `SpaceLensViewModel` starts the watcher after a scan
   (gated by `canWatchRoot`), applies updates only on the results screen (events
   during review/clean/done are staged and flushed on return), remaps the breadcrumb
   by path, clears the selection, re-baselines the staleness badge, and calls
   `noteMapChanged()` so the existing scan-id gate refuses a pre-update cart. A
   watcher-generation token drops in-flight batches from a watcher a newer scan
   replaced. MAS: `ModuleStore` passes `MASAccessStore.canWatchSpaceLensRoot` —
   only a bookmark-held folder is watched (Dev builds watch every root).
7. Tests: CleanCore suites for the coalescer, merger, builder (parity with the
   scanner), live updater (real temp trees + injected device reader for the
   boundary), and the watcher (lifecycle + one real event-delivery case);
   `SpaceLensViewModelTests` adds live-update, gate, remap, staging and
   watcher-gate coverage. No new App files → no `xcodegen generate`.

Safety: no delete path changes at all — fingerprint revalidation
(`FileIdentityValidator` in `Cleaner.clean`) and the scan-id gate keep guarding
every move; the watcher only *reads* to refresh the map.

Done when: full verification block green in the worktree; PR opened against `main`.

---

## Fan-out protocol (SOS Mac)

Each worker gets one fresh thread (`coordinate_bots`, `thread: "new"`) with a
self-contained brief: goal, worktree path, branch, files, done-when, the repo rules
that matter (Trash-only `Cleaner.clean`, Phase state machines, DesignSystem, Swift
Testing, no AI attribution, no merge). When a worker reports done, SOS Mac reviews the
diff, runs the verification block itself in that worktree, pushes fixes if needed,
opens the PR (Conventional Commit title, body: what/why, safety impact, tests run),
then closes the worker thread. Worker-G1/G2 provider failures are retried on
Worker-S1/S2. If a worker raises a design concern, SOS Mac answers in-thread; only
Phương approves merges.
