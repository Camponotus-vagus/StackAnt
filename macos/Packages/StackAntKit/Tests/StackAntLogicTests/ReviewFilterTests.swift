import StackAntCore
import Testing
@testable import StackAntLogic

/// Manual include/exclude choices must share the cap with the auto-kept frames, as in the
/// Python GUI (FilterState with manual_overrides), not be layered on top of a capped mask.
@Suite("FrameFilter.keptMask")
struct ReviewFilterTests {
    private func scored(_ values: [Double?]) -> [FrameScore] {
        values.enumerated().map { FrameScore(index: $0.offset, path: "f\($0.offset)", score: $0.element) }
    }

    @Test func forcedIncludeCountsAgainstTheCap() {
        // Python: FilterState(scores=[10]*10, threshold=0, decimation_target=5, manual_overrides={1: True})
        // -> kept_auto [0,2..9], budget 4, linspace(0, 8, 4).round() = [0, 3, 5, 8] -> {0, 4, 6, 9} + forced 1.
        let mask = FrameFilter.keptMask(for: scored(Array(repeating: 10, count: 10)), threshold: 0, cap: 5, overrides: [1: true])
        #expect(mask.filter { $0 }.count == 5)
        #expect(mask.indices.filter { mask[$0] } == [0, 1, 4, 6, 9])
    }

    @Test func forcedExcludeFreesBudgetForAnotherFrame() {
        // Without override the cap picks {0, 2, 4, 7, 9}; excluding 4 re-spreads 5 picks over the other 9.
        let mask = FrameFilter.keptMask(for: scored(Array(repeating: 10, count: 10)), threshold: 0, cap: 5, overrides: [4: false])
        #expect(mask.filter { $0 }.count == 5)
        #expect(!mask[4])
    }

    @Test func unreadableFramesAreNeverKeptEvenWhenForced() {
        let mask = FrameFilter.keptMask(for: scored([10, nil, 10]), threshold: 0, cap: nil, overrides: [1: true])
        #expect(mask == [true, false, true])
    }

    @Test func noCapKeepsThresholdAndOverrides() {
        let mask = FrameFilter.keptMask(for: scored([1, 5, 9]), threshold: 4, cap: nil, overrides: [0: true, 2: false])
        #expect(mask == [true, true, false])
    }
}
