import StackAntCore
import Testing
@testable import StackAntLogic

@Suite("FrameFilter")
struct FrameFilterTests {
    @Test func autoThresholdIsMeanMinusOnePopulationStd() {
        let scores: [Double] = [1, 2, 3, 4, 5]
        let expected = 3.0 - 2.0.squareRoot()
        #expect(abs(FrameFilter.autoThreshold(scores) - expected) < 1e-12)
    }

    @Test func autoThresholdIgnoresNonFinite() {
        #expect(FrameFilter.autoThreshold([10, .nan, 10, .infinity]) == 10)
    }

    @Test func autoThresholdOfEmptyIsZero() {
        #expect(FrameFilter.autoThreshold([]) == 0)
    }

    @Test func autoThresholdForSkipsUnreadableFrames() {
        let scored = [
            FrameScore(index: 0, path: "a", score: 10),
            FrameScore(index: 1, path: "b", score: 10),
            FrameScore(index: 2, path: "c", score: nil),
        ]
        #expect(FrameFilter.autoThreshold(for: scored) == 10)
        #expect(FrameFilter.autoThreshold(for: Array(scored[2...])) == 0)
        #expect(FrameFilter.autoThreshold(for: []) == 0)
    }

    @Test func countUnreadableCountsNilScores() {
        let scored = [
            FrameScore(index: 0, path: "a", score: 10),
            FrameScore(index: 1, path: "b", score: 10),
            FrameScore(index: 2, path: "c", score: nil),
        ]
        #expect(FrameFilter.countUnreadable(scored) == 1)
    }

    @Test func evenSubsampleKeepsEndpointsAndSpacing() {
        let result = FrameFilter.evenSubsample(Array(0..<10), target: 3)
        #expect(result == [0, 4, 9])
    }

    @Test func evenSubsampleReturnsAllWhenUnderTarget() {
        #expect(FrameFilter.evenSubsample([2, 4, 6], target: 10) == [2, 4, 6])
    }

    @Test func evenSubsampleTargetOneAndZero() {
        #expect(FrameFilter.evenSubsample(Array(0..<10), target: 1) == [0])
        #expect(FrameFilter.evenSubsample(Array(0..<10), target: 0) == [])
        #expect(FrameFilter.evenSubsample([], target: 3) == [])
    }

    @Test func suggestedDecimationBelowHighKeepsAll() {
        #expect(FrameFilter.suggestedDecimationTarget(numFrames: 40) == 40)
        #expect(FrameFilter.suggestedDecimationTarget(numFrames: 90) == 90)
    }

    @Test func suggestedDecimationAboveHighReturnsMiddle() {
        #expect(FrameFilter.suggestedDecimationTarget(numFrames: 500) == 75)
    }

    @Test func defaultsMatchPythonConfig() {
        #expect(Defaults.decimationLow == 50)
        #expect(Defaults.decimationHigh == 100)
        #expect(Defaults.jpegQuality == 95)
        #expect(Defaults.previewMaxPixels == 800)
        #expect(Defaults.method == .pyramid)
        #expect(Defaults.pyramidDepth == nil)
        #expect(Defaults.guidedRadius == 8)
        #expect(Defaults.guidedRadiusRange == 4...32)
        #expect(Defaults.dropMisaligned)
    }

    @Test func thresholdFlagsLowScoreFrames() {
        let state = FilterState(scores: [10, 1, 20, 2], threshold: 5)
        #expect(state.keptMask() == [true, false, true, false])
        #expect(state.counts() == (kept: 2, total: 4))
    }

    @Test func manualOverrideForceIncludeAndExclude() {
        let state = FilterState(
            scores: [10, 10, 10],
            threshold: 5,
            manualOverrides: [0: false, 1: true]
        )
        let mask = state.keptMask()
        #expect(mask == [false, true, true])
    }

    @Test func decimationReducesToTarget() {
        let state = FilterState(scores: Array(repeating: 10, count: 10), threshold: 5, decimationTarget: 3)
        #expect(state.keptMask().filter { $0 }.count == 3)
    }

    @Test func decimationPreservesForcedIncludeEvenOverBudget() {
        let state = FilterState(
            scores: Array(repeating: 10, count: 10),
            threshold: 5,
            decimationTarget: 2,
            manualOverrides: [7: true]
        )
        let mask = state.keptMask()
        #expect(mask[7])
        // Two total: one forced plus at most one auto.
        #expect(mask.filter { $0 }.count <= 2)
    }

    @Test func decimationDisabledWhenNil() {
        let state = FilterState(scores: Array(repeating: 10, count: 10), threshold: 5, decimationTarget: nil)
        #expect(state.keptMask().filter { $0 }.count == 10)
    }
}
