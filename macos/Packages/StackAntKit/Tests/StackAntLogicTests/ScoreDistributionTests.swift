import StackAntCore
import Testing
@testable import StackAntLogic

@Suite("ScoreDistribution")
struct ScoreDistributionTests {
    private func scored(_ values: [Double?]) -> [FrameScore] {
        values.enumerated().map { FrameScore(index: $0.offset, path: "f\($0.offset)", score: $0.element) }
    }

    /// Right-skewed like real Laplacian variances: mean - std is negative.
    private let skewed: [Double?] = [2, 3, 3, 4, 5, 5, 6, 8, 9, 300, 410, nil]

    @Test func rawAutoThresholdIsNegativeOnSkewedScores() {
        #expect(FrameFilter.autoThreshold(for: scored(skewed)) < 0)
    }

    @Test func autoThresholdIsClampedIntoTheScoreRange() {
        let distribution = ScoreDistribution(scored(skewed))
        let threshold = distribution.autoThreshold(k: 1)
        #expect(threshold == 2)
        #expect(distribution.sliderRange.contains(threshold))
    }

    @Test(arguments: [0.0, 0.5, 1.0, 1.7, 3.0])
    func clampingKeepsExactlyTheSameFrames(k: Double) {
        for values in [skewed, [10, 12, 11, 50, 9, nil, 13], [7, 7, 7]] {
            let frames = scored(values)
            let raw = FrameFilter.autoThreshold(for: frames, k: k)
            let clamped = ScoreDistribution(frames).autoThreshold(k: k)
            for cap in [nil, 3] as [Int?] {
                let before = FrameFilter.keptMask(for: frames, threshold: raw, cap: cap, overrides: [:])
                let after = FrameFilter.keptMask(for: frames, threshold: clamped, cap: cap, overrides: [:])
                #expect(before == after, "k=\(k) values=\(values) cap=\(String(describing: cap))")
            }
        }
    }

    @Test func clampLeavesInRangeThresholdsAlone() {
        let distribution = ScoreDistribution(values: [1, 5, 9])
        #expect(distribution.clamp(4) == 4)
        #expect(distribution.clamp(-3) == 1)
        #expect(distribution.clamp(12) == 9)
    }

    @Test func sliderRangeFollowsTheReadableScores() {
        #expect(ScoreDistribution(scored(skewed)).sliderRange == 2...410)
        #expect(ScoreDistribution(scored([nil, nil])).sliderRange == 0...1)
        let flat = ScoreDistribution(values: [7, 7]).sliderRange
        #expect(flat.lowerBound == 7 && flat.upperBound > 7)
    }

    @Test func emptyDistributionHasZeroThreshold() {
        let empty = ScoreDistribution(scored([nil]))
        #expect(empty.isEmpty)
        #expect(empty.autoThreshold() == 0)
        #expect(empty.clamp(-5) == -5)
        #expect(empty.histogram(bins: 4) == [0, 0, 0, 0])
    }

    @Test func histogramCountsEveryReadableScore() {
        let distribution = ScoreDistribution(values: [0, 1, 2, 3, 4, 10])
        let bins = distribution.histogram(bins: 5)
        #expect(bins == [2, 2, 1, 0, 1])
        #expect(bins.reduce(0, +) == 6)
        #expect(distribution.histogram(bins: 0) == [])
    }

    @Test func countKeptMatchesTheThresholdRule() {
        let distribution = ScoreDistribution(values: [1, 2, 2, 3, 9])
        #expect(distribution.countKept(threshold: 2) == 4)
        #expect(distribution.countKept(threshold: 2.5) == 2)
        #expect(distribution.countKept(threshold: -100) == 5)
        #expect(distribution.countKept(threshold: 100) == 0)
    }
}

@Suite("ScoreDistribution slider scale")
struct ScoreDistributionScaleTests {
    @Test func wideRightSkewedScoresUseALogScale() {
        let distribution = ScoreDistribution(values: [2, 3, 5, 8, 9, 300, 410])
        #expect(distribution.isLogarithmic)
        // The median frame sits well inside the track instead of at its left edge.
        #expect(distribution.position(of: 8) > 0.2)
        let bins = distribution.histogram(bins: 8)
        #expect(bins.reduce(0, +) == 7)
        #expect(bins.filter { $0 > 0 }.count >= 3)
    }

    @Test func narrowOrNonPositiveScoresStayLinear() {
        #expect(!ScoreDistribution(values: [10, 12, 50]).isLogarithmic)
        #expect(!ScoreDistribution(values: [0, 5, 500]).isLogarithmic)
        #expect(ScoreDistribution(values: [10, 20]).position(of: 15) == 0.5)
    }

    @Test(arguments: [[2.0, 3, 300, 410], [10.0, 12, 50], [7.0, 7]])
    func positionAndValueRoundTrip(values: [Double]) {
        let distribution = ScoreDistribution(values: values)
        for t in stride(from: 0.0, through: 1.0, by: 0.125) {
            #expect(abs(distribution.position(of: distribution.value(at: t)) - t) < 1e-9)
        }
        #expect(distribution.value(at: 0) == distribution.sliderRange.lowerBound)
        #expect(abs(distribution.value(at: 1) - distribution.sliderRange.upperBound) < 1e-9)
    }

    @Test func positionsClampToTheTrack() {
        let distribution = ScoreDistribution(values: [2, 410])
        #expect(distribution.position(of: -19.9) == 0)
        #expect(distribution.position(of: 1e9) == 1)
    }

    /// exp(log(x)) is not always x: the slider's ends must still keep every frame / the sharpest one.
    @Test func sliderEndsHitTheExactScoreBounds() {
        var seed: UInt64 = 42
        func next() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(1 << 53)
        }
        for _ in 0..<200 {
            let low = 1 + next() * 50, high = low * (20 + next() * 500)
            let values = [low, low * 2, high / 3, high]
            let d = ScoreDistribution(values: values)
            #expect(d.isLogarithmic)
            #expect(d.value(at: 0) == low)
            #expect(d.value(at: 1) == high)
            #expect(d.countKept(threshold: d.value(at: 0)) == values.count)
            #expect(d.countKept(threshold: d.value(at: 1)) == 1)
        }
    }
}
