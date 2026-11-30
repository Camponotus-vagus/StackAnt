import CoreGraphics
import Foundation
import StackAntCore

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

    public init(log: @escaping LogSink) { fatalError("not implemented") }

    /// Video → extracted TIFF frames (every `extractDecimation`-th), or folder → sorted images.
    public func load(_ source: InputSource, extractDecimation: Int, progress: @escaping ProgressHandler) async throws -> LoadedFrames { fatalError("not implemented") }

    /// Laplacian-variance sharpness per frame (nil score = unreadable).
    public func score(_ frames: LoadedFrames, progress: @escaping ProgressHandler) async throws -> [FrameScore] { fatalError("not implemented") }

    /// Auto threshold (mean − k·σ like the Python app) unless `threshold` is given, then even decimation to `cap` (nil = suggested cap).
    public func filter(_ scores: [FrameScore], k: Double = 1.0, threshold: Double? = nil, cap: Int? = nil) -> FilterResult { fatalError("not implemented") }

    /// `.auto` resolves via the Python `choose_method` rule; falls back to pyramid when focus-stack is missing.
    public func stack(_ frames: [URL], method: StackMethod, pyramid: PyramidParams, focus: FocusStackParams, progress: @escaping ProgressHandler) async throws -> StackResult { fatalError("not implemented") }

    public func previewImage(of result: StackResult, maxPixels: Int = AppInfo.previewMaxPixels) throws -> CGImage { fatalError("not implemented") }

    /// Writes `<baseName>.tif` / `<baseName>.jpg` into `directory` (atomic writes). Returns written files.
    public func export(_ result: StackResult, baseName: String, directory: URL, options: ExportOptions) throws -> [URL] { fatalError("not implemented") }

    /// Deletes this runner's temp directories.
    public func cleanup() { fatalError("not implemented") }

    public static func thumbnail(of url: URL, maxPixels: Int) -> CGImage? { fatalError("not implemented") }
    public static func focusStackAvailable() -> Bool { fatalError("not implemented") }
    public static func ffmpegAvailable() -> Bool { fatalError("not implemented") }
}

public enum BatchEvent: Sendable, Equatable {
    case itemUpdated(BatchItem)
    case log(LogLevel, String)
    case finished(done: Int, failed: Int, skipped: Int, cancelled: Int)
}

public final class BatchController: Sendable {
    /// Non-recursive, sorted, skips dot-files (AppleDouble sidecars).
    public static func discoverVideos(in folder: URL) -> [URL] { fatalError("not implemented") }

    /// Expected output files next to the video for the given export options.
    public static func outputTargets(for video: URL, export: ExportOptions) -> [URL] { fatalError("not implemented") }

    public init(videos: [URL], settings: BatchSettings, skipExisting: Bool = true) { fatalError("not implemented") }

    /// Processes every video in sequence (extract → score → auto-filter → stack → export),
    /// isolating per-video failures. Returns when done or when the calling Task is cancelled.
    public func run(events: @escaping @Sendable (BatchEvent) -> Void) async { fatalError("not implemented") }
}
