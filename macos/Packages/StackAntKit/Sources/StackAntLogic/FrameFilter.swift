import StackAntCore

/// Threshold, subsampling and decimation rules for sharpness-scored frames.
///
/// Image reading and Laplacian scoring live in StackAntEngine; this type only
/// works on the resulting scores.
public enum FrameFilter {
    /// A frame is readable when it has a finite sharpness score.
    public static func isReadable(_ score: FrameScore) -> Bool {
        guard let value = score.score else { return false }
        return value.isFinite
    }

    /// Floor threshold `mean - k * std` (population std, as numpy's default).
    /// Non-finite values are ignored; an empty input yields 0 (keep everything).
    public static func autoThreshold(_ scores: [Double], k: Double = 1.0) -> Double {
        let finite = scores.filter(\.isFinite)
        guard !finite.isEmpty else { return 0 }
        let n = Double(finite.count)
        let mean = finite.reduce(0, +) / n
        let variance = finite.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / n
        return mean - k * variance.squareRoot()
    }

    /// `autoThreshold` over readable frames only; 0 when none are readable.
    public static func autoThreshold(for scored: [FrameScore], k: Double = 1.0) -> Double {
        autoThreshold(scored.filter(isReadable).compactMap(\.score), k: k)
    }

    public static func countUnreadable(_ scored: [FrameScore]) -> Int {
        scored.reduce(0) { $0 + (isReadable($1) ? 0 : 1) }
    }

    /// Picks `target` values evenly spaced over `indices` (endpoints included), without duplicates.
    /// Positions are rounded half to even, matching numpy's `linspace(...).round()`.
    public static func evenSubsample(_ indices: [Int], target: Int) -> [Int] {
        let n = indices.count
        guard n > 0, target > 0 else { return [] }
        if n <= target { return indices }

        let last = Double(n - 1)
        let step = last / Double(target - 1)
        var picks = Set<Int>()
        for i in 0..<target {
            let position: Double
            if target == 1 {
                position = 0
            } else if i == target - 1 {
                position = last
            } else {
                position = Double(i) * step
            }
            picks.insert(indices[Int(position.rounded(.toNearestOrEven))])
        }
        return picks.sorted()
    }

    /// Kept mask for interactive filtering, as the Python GUI computes it: unreadable frames are
    /// forced out, manual overrides win over the threshold, and force-included frames use up part
    /// of the cap (nil or <= 0 = no cap).
    public static func keptMask(for scored: [FrameScore], threshold: Double, cap: Int?, overrides: [Int: Bool]) -> [Bool] {
        var state = FilterState(
            scores: scored.map { isReadable($0) ? ($0.score ?? 0) : 0 },
            threshold: threshold,
            decimationTarget: cap)
        for (index, forced) in overrides where scored.indices.contains(index) {
            state.manualOverrides[index] = forced
        }
        for (index, frame) in scored.enumerated() where !isReadable(frame) {
            state.manualOverrides[index] = false
        }
        return state.keptMask()
    }

    /// Second-stage target: keep everything up to `high`, otherwise the midpoint of `low...high`.
    public static func suggestedDecimationTarget(
        numFrames: Int,
        low: Int = Defaults.decimationLow,
        high: Int = Defaults.decimationHigh
    ) -> Int {
        if numFrames <= high { return numFrames }
        return (low + high) / 2
    }
}

/// Threshold, manual overrides and optional decimation cap for one video's frames.
///
/// `manualOverrides[i] == true` force-includes frame `i`, `false` force-excludes it.
/// Overrides win over the threshold. Decimation runs last and only drops
/// auto-kept frames; force-included frames are always kept.
public struct FilterState: Sendable, Equatable {
    public var scores: [Double]
    public var threshold: Double
    public var decimationTarget: Int?
    public var manualOverrides: [Int: Bool]

    public init(scores: [Double], threshold: Double, decimationTarget: Int? = nil, manualOverrides: [Int: Bool] = [:]) {
        self.scores = scores
        self.threshold = threshold
        self.decimationTarget = decimationTarget
        self.manualOverrides = manualOverrides
    }

    public var count: Int { scores.count }

    public func keptMask() -> [Bool] {
        let n = scores.count
        var mask = scores.map { $0 >= threshold }
        for (i, forced) in manualOverrides where (0..<n).contains(i) {
            mask[i] = forced
        }

        guard let target = decimationTarget, target > 0 else { return mask }

        let forcedIn = Set(manualOverrides.compactMap { $0.value ? $0.key : nil })
        let forcedOut = Set(manualOverrides.compactMap { $0.value ? nil : $0.key })
        let keptAuto = mask.indices.filter { mask[$0] && !forcedIn.contains($0) && !forcedOut.contains($0) }
        let budget = max(0, target - forcedIn.count)
        guard keptAuto.count > budget else { return mask }

        let chosen = Set(FrameFilter.evenSubsample(keptAuto, target: budget))
        for i in mask.indices {
            mask[i] = forcedIn.contains(i) || (mask[i] && chosen.contains(i))
        }
        return mask
    }

    /// `(kept, total)` for the current state.
    public func counts() -> (kept: Int, total: Int) {
        let mask = keptMask()
        return (mask.filter { $0 }.count, mask.count)
    }
}
