import Foundation
import Testing
@testable import CleanCore

/// Track D (#9) — measurement only, no production code changes.
///
/// Env-gated profiling harness for the single-stream Space Lens scan:
/// skipped unless `SOS_LENS_PROFILE_ROOT` names a directory, so CI and
/// everyday `swift test` runs stay green and fast (no real scan without
/// the env var). The committed artifact is the numbers + decision in
/// `docs/superpowers/specs/2026-11-29-space-lens-scan-profile-results.md`;
/// the decision rule itself lives in §Track D of
/// `2026-11-29-space-lens-safety-accuracy-design.md`.
///
/// Usage (best of 2 runs per measurement is printed; run 2 is warm cache):
/// ```
/// SOS_LENS_PROFILE_ROOT=/System swift test --filter SpaceLensScanProfileTests
/// ```
struct SpaceLensScanProfileTests {
    /// `SOS_LENS_PROFILE_WALK_ONLY=1` skips the buildTree measurements: for
    /// roots whose walk alone runs for many minutes (e.g. a cold full-disk
    /// `/System` walk), the tree-build pass would multiply the wall time
    /// without adding decision-relevant data — the rule keys on the walk rate.
    private static var walkOnly: Bool {
        ProcessInfo.processInfo.environment["SOS_LENS_PROFILE_WALK_ONLY"] == "1"
    }

    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["SOS_LENS_PROFILE_ROOT"] != nil,
            "Runs only when SOS_LENS_PROFILE_ROOT is set; skipped otherwise so CI stays fast"
        )
    )
    func walkAndBuildTreeThroughput() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["SOS_LENS_PROFILE_ROOT"])

        print("── SpaceLensScanProfile ─────────────────────────────────────")
        print("root: \(root)")
        print("protocol: 2 runs per measurement, best (warmest) run reported")

        // (a) FTSWrapper.walk alone — the raw directory-traversal rate any
        // scan design (single-stream or a future parallel one) is built on.
        // The walk yields the root entry itself; the count below includes it.
        var walkRuns: [ProfileRun] = []
        for run in 1...2 {
            let clock = ContinuousClock()
            let start = clock.now
            var items = 0
            for await _ in FTSWrapper.walk(root: root) {
                items += 1
            }
            let finished = ProfileRun(items: items, seconds: start.duration(to: clock.now).asSeconds)
            walkRuns.append(finished)
            print("walk      run \(run): items=\(finished.items)  seconds=\(finished.formattedSeconds)  items/s=\(finished.formattedRate)")
        }

        guard let bestWalk = walkRuns.min(by: { $0.seconds < $1.seconds }),
              bestWalk.seconds > 0 else {
            Issue.record("Profile produced no usable measurement — is the root readable?")
            return
        }
        print("BEST walk      : items=\(bestWalk.items)  seconds=\(bestWalk.formattedSeconds)  items/s=\(bestWalk.formattedRate)")

        if Self.walkOnly {
            print("walk-only mode: buildTree measurements skipped (SOS_LENS_PROFILE_WALK_ONLY=1)")
            print("─────────────────────────────────────────────────────────────")
            return
        }

        // (b) DiskTreeScanner.buildTree end-to-end — walk + ArenaTree build +
        // size recomputation: the full cost of one Space Lens scan pass.
        // buildTree() excludes the root entry from its flat items, so its
        // count is reported separately rather than being compared to (a)'s.
        var buildRuns: [ProfileRun] = []
        for run in 1...2 {
            let clock = ContinuousClock()
            let start = clock.now
            let (_, items, _) = await DiskTreeScanner(rootPath: root).buildTree()
            let finished = ProfileRun(items: items.count, seconds: start.duration(to: clock.now).asSeconds)
            buildRuns.append(finished)
            print("buildTree run \(run): items=\(finished.items)  seconds=\(finished.formattedSeconds)  items/s=\(finished.formattedRate)")
        }

        guard let bestBuild = buildRuns.min(by: { $0.seconds < $1.seconds }),
              bestBuild.seconds > 0 else {
            Issue.record("Profile produced no usable buildTree measurement — is the root readable?")
            return
        }

        let walkShare = bestWalk.seconds / bestBuild.seconds
        print("BEST buildTree : items=\(bestBuild.items)  seconds=\(bestBuild.formattedSeconds)  items/s=\(bestBuild.formattedRate)")
        print("walk share of total: \(String(format: "%.1f", walkShare * 100))%  (best walk seconds / best buildTree seconds)")
        print("─────────────────────────────────────────────────────────────")
    }
}

/// One timed pass over the profile root.
private struct ProfileRun: Sendable {
    let items: Int
    let seconds: Double

    var itemsPerSecond: Double {
        seconds > 0 ? Double(items) / seconds : 0
    }

    var formattedSeconds: String { String(format: "%.3f", seconds) }
    var formattedRate: String { String(format: "%.0f", itemsPerSecond) }
}

private extension Duration {
    /// Wall seconds with sub-millisecond precision (attosecond components).
    var asSeconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) * 1e-18
    }
}

/// The 2-task experiment the decision rule requires (spec §Track D): split the
/// root's top-level children into two halves, walk them concurrently, and
/// compare the wall time with walking the same halves back-to-back. Only runs
/// when `SOS_LENS_PROFILE_PARALLEL=1` (plus `SOS_LENS_PROFILE_ROOT`); CI never
/// sets either. Interleaved seq/par rounds so both see similar cache warmth;
/// each round is printed and the best of each kind is what the decision uses.
struct SpaceLensScanParallelExperimentTests {
    @Test(
        .enabled(
            if: ProcessInfo.processInfo.environment["SOS_LENS_PROFILE_ROOT"] != nil
                && ProcessInfo.processInfo.environment["SOS_LENS_PROFILE_PARALLEL"] == "1",
            "Runs only when SOS_LENS_PROFILE_ROOT and SOS_LENS_PROFILE_PARALLEL are set"
        )
    )
    func twoConcurrentWalksOverSplitRoot() async throws {
        let root = try #require(ProcessInfo.processInfo.environment["SOS_LENS_PROFILE_ROOT"])
        let children = try FileManager.default.contentsOfDirectory(atPath: root).sorted()
        try #require(children.count >= 2, "profile root needs at least two top-level entries")

        let pathFor: (String) -> String = { (root as NSString).appendingPathComponent($0) }
        let half = (children.count + 1) / 2
        let groupA = children[..<half].map(pathFor)
        let groupB = children[half...].map(pathFor)

        func walkCount(paths: [String]) async -> Int {
            var count = 0
            for path in paths {
                for await _ in FTSWrapper.walk(root: path) { count += 1 }
            }
            return count
        }

        func timed(_ label: String, parallel: Bool) async -> (items: Int, seconds: Double) {
            let clock = ContinuousClock()
            let start = clock.now
            let items: Int
            if parallel {
                async let a = walkCount(paths: groupA)
                async let b = walkCount(paths: groupB)
                let (aCount, bCount) = await (a, b)
                items = aCount + bCount
            } else {
                let aCount = await walkCount(paths: groupA)
                let bCount = await walkCount(paths: groupB)
                items = aCount + bCount
            }
            let seconds = start.duration(to: clock.now).asSeconds
            let rate = seconds > 0 ? Double(items) / seconds : 0
            print("\(label): items=\(items)  seconds=\(String(format: "%.3f", seconds))  items/s=\(String(format: "%.0f", rate))")
            return (items, seconds)
        }

        print("── 2-task experiment ────────────────────────────────────────")
        print("root: \(root)  top-level entries: \(children.count) (split \(groupA.count)/\(groupB.count))")
        // Interleave so cache warmth is comparable between the two shapes.
        var seq: [(Int, Double)] = []
        var par: [(Int, Double)] = []
        for round in 1...2 {
            seq.append(await timed("sequential round \(round)", parallel: false))
            par.append(await timed("parallel   round \(round)", parallel: true))
        }
        guard let bestSeq = seq.min(by: { $0.1 < $1.1 }),
              let bestPar = par.min(by: { $0.1 < $1.1 }),
              bestPar.1 > 0 else {
            Issue.record("2-task experiment produced no usable measurement")
            return
        }
        let speedup = bestSeq.1 / bestPar.1
        print("BEST sequential: seconds=\(String(format: "%.3f", bestSeq.1))")
        print("BEST parallel   : seconds=\(String(format: "%.3f", bestPar.1))")
        print("speedup (sequential wall / parallel wall): \(String(format: "%.2f", speedup))×")
        print("─────────────────────────────────────────────────────────────")
    }
}
