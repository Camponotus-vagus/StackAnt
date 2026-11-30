import Foundation
import StackAntCore

/// Range and shape of the readable sharpness scores, for presenting the blur threshold.
///
/// `mean - k * std` is often negative on real focus-pull videos (the scores are heavily
/// right-skewed), which puts a slider at its far end and shows a meaningless number.
/// Clamping into `[min, max]` of the readable scores keeps exactly the same frames for any
/// `k >= 0`: everything below `min` keeps every readable frame, as does `min` itself with the
/// `score >= threshold` rule, and `mean - k * std` can never exceed `max`.
public struct ScoreDistribution: Sendable, Equatable {
    /// Readable scores, ascending.
    public let sorted: [Double]

    public init(_ scored: [FrameScore]) {
        sorted = scored.filter(FrameFilter.isReadable).compactMap(\.score).sorted()
    }

    public init(values: [Double]) {
        sorted = values.filter(\.isFinite).sorted()
    }

    public var isEmpty: Bool { sorted.isEmpty }
    public var minimum: Double? { sorted.first }
    public var maximum: Double? { sorted.last }

    /// Slider bounds: the readable score range, widened when it is a single value so a
    /// `ClosedRange`-based control stays usable. `0...1` without readable scores.
    public var sliderRange: ClosedRange<Double> {
        guard let low = minimum, let high = maximum else { return 0...1 }
        if high > low { return low...high }
        let pad = max(abs(low) * 0.01, 1)
        return low...(high + pad)
    }

    /// `threshold` moved into `[min, max]` of the readable scores; unchanged without scores.
    public func clamp(_ threshold: Double) -> Double {
        guard let low = minimum, let high = maximum, threshold.isFinite else { return threshold }
        return min(max(threshold, low), high)
    }

    /// The auto threshold for these scores, clamped into their range.
    public func autoThreshold(k: Double = 1.0) -> Double {
        guard !sorted.isEmpty else { return 0 }
        return clamp(FrameFilter.autoThreshold(sorted, k: k))
    }

    /// True when the slider and histogram use a log scale: all scores positive and spread over
    /// more than a decade, as Laplacian variances usually are. A linear scale would squeeze
    /// nearly every frame into the leftmost few percent of the track.
    public var isLogarithmic: Bool {
        guard let low = minimum, let high = maximum, low > 0 else { return false }
        return high / low > 10
    }

    /// Position in `0...1` along the slider for a score or threshold, clamped to the ends.
    public func position(of value: Double) -> Double {
        let range = sliderRange
        let t: Double
        if isLogarithmic {
            t = (log(max(value, range.lowerBound)) - log(range.lowerBound))
                / (log(range.upperBound) - log(range.lowerBound))
        } else {
            t = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
        }
        return t.isFinite ? min(max(t, 0), 1) : 0
    }

    /// Inverse of `position(of:)`.
    public func value(at position: Double) -> Double {
        let range = sliderRange
        let t = min(max(position, 0), 1)
        // exp(log(x)) is often off by an ulp: the ends must land on the scores themselves, or
        // the far left drops the least sharp frame and the far right keeps none.
        if t == 0 { return range.lowerBound }
        if t == 1 { return range.upperBound }
        let v: Double
        if isLogarithmic {
            v = exp(log(range.lowerBound) + t * (log(range.upperBound) - log(range.lowerBound)))
        } else {
            v = range.lowerBound + t * (range.upperBound - range.lowerBound)
        }
        return min(max(v, range.lowerBound), range.upperBound)
    }

    /// Counts per equal-width bin along the slider track (linear or log, see `isLogarithmic`);
    /// the maximum falls in the last bin.
    public func histogram(bins: Int) -> [Int] {
        guard bins > 0 else { return [] }
        var counts = Array(repeating: 0, count: bins)
        guard !sorted.isEmpty else { return counts }
        for value in sorted {
            counts[min(Int(position(of: value) * Double(bins)), bins - 1)] += 1
        }
        return counts
    }

    /// Number of readable scores that pass `score >= threshold`.
    public func countKept(threshold: Double) -> Int {
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid] < threshold { low = mid + 1 } else { high = mid }
        }
        return sorted.count - low
    }
}
