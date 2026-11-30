import StackAntCore
import Testing
@testable import StackAntLogic

@Suite("MethodChooser")
struct MethodChooserTests {
    @Test func smallStackSmallResolutionPicksPyramid() throws {
        #expect(try MethodChooser.choose(frameCount: 30, width: 1920, height: 1080) == .pyramid)
    }

    @Test func frameCountThresholdIsInclusive() throws {
        #expect(try MethodChooser.choose(frameCount: 50, width: 1920, height: 1080) == .pyramid)
        #expect(try MethodChooser.choose(frameCount: 51, width: 1920, height: 1080) == .focusStack)
    }

    @Test func resolutionThresholdIsInclusive() throws {
        #expect(try MethodChooser.choose(frameCount: 30, width: 2048, height: 2048) == .pyramid)
        #expect(try MethodChooser.choose(frameCount: 30, width: 2049, height: 1080) == .focusStack)
        #expect(try MethodChooser.choose(frameCount: 30, width: 1080, height: 2049) == .focusStack)
    }

    @Test func deepStackForcesFocusStack() throws {
        #expect(try MethodChooser.choose(frameCount: 200, width: 1920, height: 1080) == .focusStack)
    }

    @Test func zeroFramesThrows() {
        #expect(throws: StackAntLogicError.nonPositiveFrameCount(0)) {
            try MethodChooser.choose(frameCount: 0, width: 1920, height: 1080)
        }
    }

    @Test func negativeFramesThrows() {
        #expect(throws: StackAntLogicError.nonPositiveFrameCount(-3)) {
            try MethodChooser.choose(frameCount: -3, width: 1920, height: 1080)
        }
    }

    @Test func oneFrameIsPyramid() throws {
        #expect(try MethodChooser.choose(frameCount: 1, width: 100, height: 100) == .pyramid)
    }

    @Test func pyramidUnavailableForcesFocusStack() throws {
        #expect(try MethodChooser.choose(frameCount: 10, width: 800, height: 600, pyramidAvailable: false) == .focusStack)
        #expect(try MethodChooser.choose(frameCount: 10, width: 800, height: 600, pyramidAvailable: true) == .pyramid)
    }
}
