import CoreGraphics
import Foundation
import StackAntCore
import StackAntEngine
import StackAntIO
import StackAntLogic

// Public contract consumed by the SwiftUI app and the CLI. Signatures are
// frozen; bodies are implemented in phase 2. Cancellation = Swift Task
// cancellation (throw StackAntError.cancelled / CancellationError).

public enum InputSource: Sendable, Equatable {
    case video(URL)
    case folder(URL)
}

public struct LoadedFrames: Sendable {
    public let source: InputSource
    public let frameURLs: [URL]
    public let width: Int
    public let height: Int
    public init(source: InputSource, frameURLs: [URL], width: Int, height: Int) {
        self.source = source
        self.frameURLs = frameURLs
        self.width = width
        self.height = height
    }
}

public struct FilterResult: Sendable, Equatable {
    public let scores: [FrameScore]
    public let threshold: Double
    /// Indices into `scores` that survive the threshold + cap, in order.
    public let keptIndices: [Int]
    public let unreadable: Int
    public let suggestedCap: Int
    public init(scores: [FrameScore], threshold: Double, keptIndices: [Int], unreadable: Int, suggestedCap: Int) {
        self.scores = scores
        self.threshold = threshold
        self.keptIndices = keptIndices
        self.unreadable = unreadable
        self.suggestedCap = suggestedCap
    }
}

public struct StackResult: Sendable, Equatable {
    /// Stacked image as a 16-bit RGB TIFF in the session temp dir.
    public let tiffURL: URL
    /// Resolved method (never `.auto`).
    public let method: StackMethod
    public let width: Int
    public let height: Int
    public let elapsed: Duration
    public init(tiffURL: URL, method: StackMethod, width: Int, height: Int, elapsed: Duration) {
        self.tiffURL = tiffURL
        self.method = method
        self.width = width
        self.height = height
        self.elapsed = elapsed
    }
}

public final class PipelineRunner: Sendable {
    public typealias ProgressHandler = @Sendable (StageProgress) -> Void

    let log: LogSink
    let tools: ToolLocator
    let workspace: TempWorkspace

    public init(log: @escaping LogSink) {
        self.log = log
        self.tools = .shared
        self.workspace = PipelineRunner.registerWorkspace(TempWorkspace())
    }

    deinit {
        workspace.cleanupAll()
        PipelineRunner.unregisterWorkspace(workspace)
    }

    /// Video → extracted TIFF frames (every `extractDecimation`-th), or folder → sorted images.
    public func load(_ source: InputSource, extractDecimation: Int, progress: @escaping ProgressHandler) async throws -> LoadedFrames {
        try checkCancelled()
        switch source {
        case .video(let video):
            guard FileManager.default.fileExists(atPath: video.path(percentEncoded: false)) else {
                throw StackAntError.unreadableInput("\(video.lastPathComponent) does not exist")
            }
            let directory: URL
            do { directory = try workspace.makeDirectory(prefix: "stackant_frames_") } catch {
                throw StackAntError.extractionFailed("cannot create temp directory: \(error.localizedDescription)")
            }
            do {
                let extracted = try await VideoFrameExtractor(tools: tools, log: log).extract(
                    video: video, into: directory, decimation: max(1, extractDecimation),
                    progress: { progress(StageProgress(fraction: $0, label: "Extracting frames")) })
                try checkCancelled()
                guard !extracted.frameURLs.isEmpty else {
                    throw StackAntError.extractionFailed("no frames could be extracted from \(video.lastPathComponent)")
                }
                log(.info, "Extracted \(extracted.frameURLs.count) frames (\(extracted.width)x\(extracted.height), \(extracted.backend.rawValue))")
                return LoadedFrames(source: source, frameURLs: extracted.frameURLs, width: extracted.width, height: extracted.height)
            } catch {
                workspace.remove(directory)
                throw PipelineRunner.normalize(error)
            }
        case .folder(let folder):
            let images = FolderLoader.listImages(in: folder)
            guard let first = images.first else {
                throw StackAntError.unreadableInput("no supported images in \(folder.lastPathComponent)")
            }
            guard let size = FolderLoader.imageSize(of: first) else {
                throw StackAntError.unreadableInput("cannot read \(first.lastPathComponent)")
            }
            log(.info, "Folder \(folder.lastPathComponent): \(images.count) images (\(size.width)x\(size.height))")
            progress(StageProgress(fraction: 1, label: "Loaded folder"))
            return LoadedFrames(source: source, frameURLs: images, width: size.width, height: size.height)
        }
    }

    /// Laplacian-variance sharpness per frame (nil score = unreadable).
    public func score(_ frames: LoadedFrames, progress: @escaping ProgressHandler) async throws -> [FrameScore] {
        try checkCancelled()
        do {
            return try await Sharpness.score(urls: frames.frameURLs, progress: progress)
        } catch {
            throw PipelineRunner.normalize(error)
        }
    }

    /// Auto threshold (mean − k·σ like the Python app) unless `threshold` is given, then even decimation to `cap` (nil = suggested cap).
    public func filter(_ scores: [FrameScore], k: Double = 1.0, threshold: Double? = nil, cap: Int? = nil) -> FilterResult {
        let unreadable = FrameFilter.countUnreadable(scores)
        let limit = threshold ?? FrameFilter.autoThreshold(for: scores, k: k)
        let suggested = FrameFilter.suggestedDecimationTarget(numFrames: scores.count)
        var state = FilterState(
            scores: scores.map { FrameFilter.isReadable($0) ? ($0.score ?? 0) : 0 },
            threshold: limit,
            decimationTarget: (cap ?? 0) > 0 ? cap : suggested)
        // Unreadable frames never count toward the cap, whatever the threshold is.
        for (position, frame) in scores.enumerated() where !FrameFilter.isReadable(frame) {
            state.manualOverrides[position] = false
        }
        let mask = state.keptMask()
        let kept = mask.indices.filter { mask[$0] }
        return FilterResult(scores: scores, threshold: limit, keptIndices: kept, unreadable: unreadable, suggestedCap: suggested)
    }

    /// `.auto` resolves via the Python `choose_method` rule; falls back to pyramid when focus-stack is missing.
    public func stack(_ frames: [URL], method: StackMethod, pyramid: PyramidParams, focus: FocusStackParams, progress: @escaping ProgressHandler) async throws -> StackResult {
        try checkCancelled()
        guard let first = frames.first else { throw StackAntError.stackingFailed("no frames to stack") }
        let resolved = try resolveMethod(method, frames: frames, first: first)

        let outputDir: URL
        do { outputDir = try workspace.makeDirectory(prefix: "stackant_out_") } catch {
            throw StackAntError.stackingFailed("cannot create temp directory: \(error.localizedDescription)")
        }
        let output = outputDir.appending(component: "stacked.tif")
        let clock = ContinuousClock()
        let started = clock.now
        let width: Int, height: Int
        do {
            switch resolved {
            case .pyramid, .auto:
                (width, height) = try await PyramidStacker.stack(
                    frameURLs: frames, params: pyramid, outputURL: output, progress: progress, log: log)
            case .focusStack:
                let runner = FocusStackRunner(tools: tools, log: log)
                let highest = LockedBox<Double>(0)
                _ = try await runner.stack(
                    frames: frames, output: output, params: focus,
                    progress: { fraction in
                        // focus-stack's "[N/M]" counter jumps back while it works on several steps at once.
                        let shown = highest.mutate { $0 = max($0, fraction); return $0 }
                        progress(StageProgress(fraction: shown, label: "Stacking (focus-stack)"))
                    })
                try checkCancelled()
                (width, height) = try await PipelineRunner.ensure16Bit(output)
            }
        } catch {
            workspace.remove(outputDir)
            throw PipelineRunner.normalize(error)
        }
        return StackResult(tiffURL: output, method: resolved,
                           width: width, height: height, elapsed: clock.now - started)
    }

    public func previewImage(of result: StackResult, maxPixels: Int = AppInfo.previewMaxPixels) throws -> CGImage {
        if let thumb = ImageFile.thumbnail(result.tiffURL, maxPixels: maxPixels) { return thumb }
        do {
            return ImageFile.cgImage(from: try ImageFile.load(result.tiffURL), maxPixels: maxPixels)
        } catch {
            throw StackAntError.unreadableInput("cannot build a preview: \(error.localizedDescription)")
        }
    }

    /// Writes `<baseName>.tif` / `<baseName>.jpg` into `directory` (atomic writes). Returns written files.
    public func export(_ result: StackResult, baseName: String, directory: URL, options: ExportOptions) throws -> [URL] {
        do {
            return try Exporter.export(source: result.tiffURL, baseName: baseName, directory: directory, options: options)
        } catch let error as StackAntError {
            throw error
        } catch {
            throw StackAntError.exportFailed(error.localizedDescription)
        }
    }

    /// Deletes this runner's temp directories.
    public func cleanup() {
        workspace.cleanupAll()
    }

    public static func thumbnail(of url: URL, maxPixels: Int) -> CGImage? {
        ImageFile.thumbnail(url, maxPixels: maxPixels)
    }

    public static func focusStackAvailable() -> Bool { ToolLocator.shared.focusStack != nil }
    public static func ffmpegAvailable() -> Bool { ToolLocator.shared.ffmpeg != nil }
}

public enum BatchEvent: Sendable, Equatable {
    case itemUpdated(BatchItem)
    case log(LogLevel, String)
    case finished(done: Int, failed: Int, skipped: Int, cancelled: Int)
}

public final class BatchController: Sendable {
    let videos: [URL]
    let settings: BatchSettings
    let skipExisting: Bool

    /// Non-recursive, sorted, skips dot-files (AppleDouble sidecars).
    public static func discoverVideos(in folder: URL) -> [URL] {
        BatchNaming.discoverVideos(in: folder)
    }

    /// Expected output files next to the video for the given export options.
    public static func outputTargets(for video: URL, export: ExportOptions) -> [URL] {
        BatchNaming.outputTargets(for: video, export: export)
    }

    public init(videos: [URL], settings: BatchSettings, skipExisting: Bool = true) {
        self.videos = videos
        self.settings = settings
        self.skipExisting = skipExisting
    }

    /// Processes every video in sequence (extract → score → auto-filter → stack → export),
    /// isolating per-video failures. Returns when done or when the calling Task is cancelled.
    public func run(events: @escaping @Sendable (BatchEvent) -> Void) async {
        var items = videos.map { BatchItem(videoPath: $0.path(percentEncoded: false)) }
        for item in items { events(.itemUpdated(item)) }
        let log: LogSink = { level, message in events(.log(level, message)) }

        for index in items.indices {
            let video = videos[index]
            if Task.isCancelled {
                items[index].status = .cancelled
                items[index].step = ""
                items[index].message = "cancelled before start"
                events(.itemUpdated(items[index]))
                continue
            }
            if skipExisting && BatchNaming.isAlreadyDone(video: video, export: settings.export) {
                items[index].status = .skipped
                items[index].message = "outputs already exist"
                events(.itemUpdated(items[index]))
                continue
            }

            let reporter = ItemReporter(item: items[index], events: events)
            reporter.update { $0.status = .running; $0.step = "extract" }
            do {
                let written = try await process(video: video, reporter: reporter, log: log)
                reporter.update {
                    $0.status = .done
                    $0.step = "export"
                    $0.outputPaths = written.map { $0.path(percentEncoded: false) }
                    $0.message = written.isEmpty ? "already present" : written.map(\.lastPathComponent).joined(separator: ", ")
                }
            } catch {
                if Task.isCancelled || isCancelled(error) {
                    reporter.update { $0.status = .cancelled; $0.message = "cancelled" }
                } else {
                    let message = Self.firstLine(of: error)
                    reporter.update { $0.status = .failed; $0.message = message }
                    log(.error, "[batch] \(video.lastPathComponent) failed: \(message)")
                }
            }
            items[index] = reporter.item
        }

        func count(_ status: BatchItemStatus) -> Int { items.reduce(0) { $0 + ($1.status == status ? 1 : 0) } }
        events(.finished(done: count(.done), failed: count(.failed), skipped: count(.skipped), cancelled: count(.cancelled)))
    }

    private func isCancelled(_ error: Error) -> Bool {
        if case StackAntError.cancelled = PipelineRunner.normalize(error) { return true }
        return false
    }

    /// One line for `BatchItem.message`; a trailing colon (tool errors put the detail on the next line) pulls that line in.
    static func firstLine(of error: Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        var lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }[...]
        guard var line = lines.popFirst() else { return "failed" }
        if line.hasSuffix(":"), let next = lines.first { line += " " + next }
        return line
    }
}
