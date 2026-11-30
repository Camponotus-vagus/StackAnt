import Foundation
import StackAntCore
import StackAntEngine
import StackAntIO
import StackAntLogic

/// Holds one batch item's mutable state and emits `itemUpdated` on every change.
/// Progress updates are throttled to 10% steps because `BatchItem` has no progress field;
/// the percentage is written into `message` while the item runs.
final class ItemReporter: Sendable {
    private struct State {
        var item: BatchItem
        var lastBucket = -1
    }
    private let state: LockedBox<State>
    private let events: @Sendable (BatchEvent) -> Void

    init(item: BatchItem, events: @escaping @Sendable (BatchEvent) -> Void) {
        self.state = LockedBox(State(item: item))
        self.events = events
    }

    var item: BatchItem { state.value.item }

    func update(_ change: (inout BatchItem) -> Void) {
        let snapshot = state.mutate { s -> BatchItem in
            change(&s.item)
            s.lastBucket = -1
            return s.item
        }
        events(.itemUpdated(snapshot))
    }

    func step(_ name: String) {
        update { $0.step = name; $0.message = "" }
    }

    /// Maps a stage fraction onto the item's overall 0...1 range.
    func progress(_ stage: StageProgress, from start: Double, to end: Double) {
        let overall = start + (end - start) * min(max(stage.fraction, 0), 1)
        let bucket = Int(overall * 10)
        let snapshot = state.mutate { s -> BatchItem? in
            guard bucket != s.lastBucket else { return nil }
            s.lastBucket = bucket
            s.item.message = "\(stage.label) \(bucket * 10)%"
            return s.item
        }
        if let snapshot { events(.itemUpdated(snapshot)) }
    }
}

extension BatchController {
    /// One video, start to finish. Writes only the output files that do not exist yet.
    func process(video: URL, reporter: ItemReporter, log: @escaping LogSink) async throws -> [URL] {
        let runner = PipelineRunner(log: log)
        defer { runner.cleanup() }
        let name = video.lastPathComponent

        reporter.step("extract")
        let loaded: LoadedFrames
        do {
            loaded = try await runner.load(.video(video), extractDecimation: settings.extractDecimation) {
                reporter.progress($0, from: 0, to: 0.40)
            }
        } catch StackAntError.unreadableInput(let reason) {
            // ffmpeg's own output is already in the log; the item gets the short form.
            throw BatchItemFailure(message: "Not a readable video: \(reason)")
        }
        try Task.checkCancellation()

        reporter.step("score")
        let scores = try await runner.score(loaded) { reporter.progress($0, from: 0.40, to: 0.55) }
        try Task.checkCancellation()
        let filtered = runner.filter(scores, cap: settings.cap)
        if filtered.unreadable > 0 {
            log(.warning, "[batch] \(name): \(filtered.unreadable) frame(s) could not be read; excluded")
        }
        guard !filtered.keptIndices.isEmpty else {
            throw StackAntError.stackingFailed("no frames kept after filtering")
        }
        log(.info, "[batch] \(name): keeping \(filtered.keptIndices.count) of \(scores.count) frames")
        let kept = filtered.keptIndices.map { loaded.frameURLs[$0] }

        reporter.step("stack")
        let result = try await runner.stack(
            kept, method: settings.method, pyramid: settings.pyramidParams, focus: settings.focusParams
        ) { reporter.progress($0, from: 0.55, to: 0.90) }
        try Task.checkCancellation()

        reporter.step("export")
        var written: [URL] = []
        do {
            for target in BatchNaming.outputTargets(for: video, export: settings.export)
            where !FileManager.default.fileExists(atPath: target.path(percentEncoded: false)) {
                if target.pathExtension == "tif" {
                    try Exporter.exportTIFF(from: result.tiffURL, to: target)
                } else {
                    try Exporter.exportJPEG(from: result.tiffURL, to: target, quality: settings.export.jpegQuality)
                }
                written.append(target)
            }
        } catch let error as StackAntError {
            throw error
        } catch {
            throw StackAntError.exportFailed(error.localizedDescription)
        }
        return written
    }
}

/// A batch item failure whose text is shown as is (no "Frame extraction failed:" prefix).
struct BatchItemFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
