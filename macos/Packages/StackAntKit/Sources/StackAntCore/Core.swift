import Foundation

/// Interleaved RGB, Float32 in 0...1, row-major. The common in-memory image type
/// shared by every module.
public struct RGBImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) {
        precondition(pixels.count == width * height * 3)
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, fill: Float = 0) {
        self.init(width: width, height: height, pixels: [Float](repeating: fill, count: width * height * 3))
    }
}

public enum StackMethod: String, Sendable, Codable, CaseIterable {
    case pyramid
    case focusStack = "focus-stack"
    case auto
}

public struct PyramidParams: Sendable, Codable, Equatable {
    /// nil = automatic depth
    public var depth: Int?
    public var guidedRadius: Int
    public var align: Bool
    public init(depth: Int? = nil, guidedRadius: Int = 8, align: Bool = true) {
        self.depth = depth
        self.guidedRadius = guidedRadius
        self.align = align
    }
}

public struct FocusStackParams: Sendable, Codable, Equatable {
    public var consistency: Int
    public var denoise: Bool
    public var sharpStrength: Int
    public var noOpenCL: Bool
    public init(consistency: Int = 2, denoise: Bool = true, sharpStrength: Int = 1, noOpenCL: Bool = true) {
        self.consistency = consistency
        self.denoise = denoise
        self.sharpStrength = sharpStrength
        self.noOpenCL = noOpenCL
    }
}

public struct ExportOptions: Sendable, Codable, Equatable {
    public var tiff: Bool
    public var jpeg: Bool
    public var jpegQuality: Int
    public init(tiff: Bool = true, jpeg: Bool = true, jpegQuality: Int = 95) {
        self.tiff = tiff
        self.jpeg = jpeg
        self.jpegQuality = jpegQuality
    }
}

public struct FrameScore: Sendable, Equatable, Codable {
    public let index: Int
    public let path: String
    /// nil = unreadable frame
    public let score: Double?
    public init(index: Int, path: String, score: Double?) {
        self.index = index
        self.path = path
        self.score = score
    }
}

public struct BatchSettings: Sendable, Codable, Equatable {
    public var method: StackMethod
    /// Keep every Nth frame at extraction.
    public var extractDecimation: Int
    /// Filter decimation cap; nil = per-video suggestion.
    public var cap: Int?
    public var focusParams: FocusStackParams
    public var pyramidParams: PyramidParams
    public var export: ExportOptions
    public init(method: StackMethod = .auto, extractDecimation: Int = 1, cap: Int? = nil,
                focusParams: FocusStackParams = .init(), pyramidParams: PyramidParams = .init(),
                export: ExportOptions = .init()) {
        self.method = method
        self.extractDecimation = extractDecimation
        self.cap = cap
        self.focusParams = focusParams
        self.pyramidParams = pyramidParams
        self.export = export
    }
}

public enum BatchItemStatus: String, Sendable, Codable {
    case pending, running, done, failed, skipped, cancelled
}

public struct BatchItem: Sendable, Identifiable, Equatable {
    public var id: String { videoPath }
    public let videoPath: String
    public var status: BatchItemStatus = .pending
    public var step: String = ""
    public var message: String = ""
    public var outputPaths: [String] = []
    public init(videoPath: String) { self.videoPath = videoPath }
}

/// Progress fraction 0...1 plus a short human label.
public struct StageProgress: Sendable, Equatable {
    public let fraction: Double
    public let label: String
    public init(fraction: Double, label: String) {
        self.fraction = fraction
        self.label = label
    }
}

public enum LogLevel: String, Sendable { case info, warning, error }

/// Thread-safe sink for log lines (the app's log panel, or stderr in the CLI).
public typealias LogSink = @Sendable (LogLevel, String) -> Void

public enum StackAntError: Error, LocalizedError, Sendable {
    case unreadableInput(String)
    case extractionFailed(String)
    case stackingFailed(String)
    case exportFailed(String)
    case toolMissing(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .unreadableInput(let m): "Unreadable input: \(m)"
        case .extractionFailed(let m): "Frame extraction failed: \(m)"
        case .stackingFailed(let m): "Stacking failed: \(m)"
        case .exportFailed(let m): "Export failed: \(m)"
        case .toolMissing(let m): "Missing tool: \(m)"
        case .cancelled: "Cancelled"
        }
    }
}

public enum AppInfo {
    public static let name = "StackAnt"
    public static let version = "0.4.0"
    public static let previewMaxPixels = 800
}
