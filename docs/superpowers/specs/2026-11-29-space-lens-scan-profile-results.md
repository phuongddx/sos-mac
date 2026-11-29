# Space Lens scan profile — results & decision (#9)

Date: 2026-11-29 · Machine: Apple M3 Pro, macOS 27.0.1, 460 GB APFS (internal NVMe)
· Harness: `Packages/CleanCore/Tests/CleanCoreTests/SpaceLensScanProfileTests.swift`
(env-gated — `SOS_LENS_PROFILE_ROOT` enables it, so CI and normal `swift test`
runs skip the real scans entirely; `SOS_LENS_PROFILE_WALK_ONLY=1` skips the
tree-build measurements; `SOS_LENS_PROFILE_PARALLEL=1` adds the 2-task
experiment). Every number below is the best (warmest) of 2 runs, printed by the
harness itself. Decision rule: implement parallel scanning only if the walk
alone exceeds ~5 s per 500k items **and** a 2-task experiment shows ≥ 1.5×
speedup (spec §Track D, `2026-11-29-space-lens-safety-accuracy-design.md`).

## Measurements

| Root | Items | Best wall time | Rate | Per 500k items |
|---|---:|---:|---:|---:|
| Synthetic tree (100 000 empty files, 1 000 dirs, `/tmp`) | 101 001 | 0.897 s | 112 539/s | 4.4 s |
| Real dev tree `~/Projects/next-labs` (repos, `node_modules`, git objects) | 1 483 562 | 56.6–59.7 s | 24 854–26 219/s | ~19–21 s |
| `/System` on main — crosses the firmlink into the Data volume (no `FTS_XDEV` yet), effectively a full-disk walk | 8 036 944 | 380.3 s | 21 132/s | 23.7 s |

End-to-end `buildTree` (walk + ArenaTree build + size recompute) on the real
dev tree: 56.6 s / 1 483 581 items = 26 219 items/s — statistically the same as
the walk alone. **The tree build adds nothing; the walk is the whole scan.**

## 2-task experiment (the shape #9 would implement)

Split the real dev tree's 33 top-level entries into two halves (17/16), walk
them concurrently vs. back-to-back, interleaved rounds so both see similar cache
warmth:

| Shape | Best wall time | Rate |
|---|---:|---:|
| Sequential (one stream, both halves) | 59.692 s | 24 854/s |
| Parallel (two streams, one per half) | 52.294 s | 28 370/s |
| **Speedup** | | **1.14×** |

## Decision

**Do not implement #9 (parallel scan) now.** Condition 1 of the rule is met on
real trees (~19–24 s per 500k items, well over 5 s), but condition 2 fails
outright: two concurrent FTS streams gain only **1.14×**, far below the 1.5×
bar. The evidence says the real-tree walk is I/O-bound on metadata, not
CPU-bound on the walker: the same code does 112 539 items/s when the tree's
metadata is fully cached (synthetic tree), and adding a second stream barely
moves the wall time because one NVMe stream already keeps the disk busy.

A 14 % scan speedup is not worth the added complexity (top-level splitting,
sorted-order preservation for `ArenaTree`'s parent-before-child indexing, and
progress accounting across streams). The follow-up that actually addresses the
pain behind #9 is the full #7 variant — FSEvents live updates with partial
rescan — which avoids re-walking unchanged subtrees entirely instead of walking
them slightly faster. Revisit #9 only if scans move to a multi-disk or
network-volume context.

## Notes

- The `/System` number was taken on `main`'s walker, which has no `FTS_XDEV`
  (Track B adds it): the walk descends into `/System/Volumes/Data` and scans
  essentially the whole disk. After Track B merges, a `/System` scan stays on
  the system volume and counts far fewer items.
- The earlier attempt to profile `/System` with the full harness (walk × 2 +
  `buildTree` × 2 over 8 M items in a Debug build) ran for 36+ minutes without
  finishing — that is why the harness gained the `SOS_LENS_PROFILE_WALK_ONLY`
  mode: for roots whose walk alone takes minutes, the tree-build pass multiplies
  wall time without adding decision-relevant data.
- Reproduce:
  ```bash
  cd Packages/CleanCore
  SOS_LENS_PROFILE_ROOT=<dir> swift test --filter SpaceLensScanProfileTests
  SOS_LENS_PROFILE_ROOT=<dir> SOS_LENS_PROFILE_WALK_ONLY=1 swift test --filter SpaceLensScanProfileTests
  SOS_LENS_PROFILE_ROOT=<dir> SOS_LENS_PROFILE_PARALLEL=1 swift test --filter SpaceLensScan
  ```
