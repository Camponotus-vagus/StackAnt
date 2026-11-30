import Foundation
import Observation
import StackAntPipeline

/// Availability of the optional external tools. Probed lazily (never at launch)
/// and off the main thread.
@MainActor @Observable
final class ToolStatus {
    static let shared = ToolStatus()

    private(set) var focusStack: Bool?
    private(set) var ffmpeg: Bool?
    private var probing = false

    func refresh() async {
        guard !probing else { return }
        probing = true
        defer { probing = false }
        let result = await Task.detached(priority: .utility) {
            (PipelineRunner.focusStackAvailable(), PipelineRunner.ffmpegAvailable())
        }.value
        focusStack = result.0
        ffmpeg = result.1
    }

    func refreshIfNeeded() async {
        if focusStack == nil { await refresh() }
    }
}
