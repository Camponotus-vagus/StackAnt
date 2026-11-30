import StackAntCore

public enum StackAntLogicError: Error, Equatable, Sendable {
    case nonPositiveFrameCount(Int)
}

/// Auto-mode rule: which stacker to use for a given input.
///
/// This is a documented heuristic, not a published rule. Pyramid suits small,
/// modest-resolution stacks; focus-stack scales better to deeper stacks.
public enum MethodChooser {
    public static let maxFramesForPyramid = 50
    public static let maxLongestEdgeForPyramid = 2048

    /// Returns `.pyramid` for stacks of at most `maxFramesForPyramid` frames whose longest edge
    /// is at most `maxLongestEdgeForPyramid` pixels, otherwise `.focusStack`.
    /// Always `.focusStack` when the pyramid backend is unavailable.
    public static func choose(
        frameCount: Int,
        width: Int,
        height: Int,
        pyramidAvailable: Bool = true
    ) throws -> StackMethod {
        guard frameCount > 0 else { throw StackAntLogicError.nonPositiveFrameCount(frameCount) }
        guard pyramidAvailable else { return .focusStack }
        let smallStack = frameCount <= maxFramesForPyramid
        let smallEdge = max(width, height) <= maxLongestEdgeForPyramid
        return smallStack && smallEdge ? .pyramid : .focusStack
    }
}
