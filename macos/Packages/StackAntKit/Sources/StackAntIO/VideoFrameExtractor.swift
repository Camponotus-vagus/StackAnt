import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import StackAntCore

public enum ExtractionBackend: String, Sendable { case avFoundation, ffmpeg }

public enum ExtractionPreference: Sendable {
    /// AVFoundation first, ffmpeg when AVFoundation cannot open or decode the file.
    case automatic
    case avFoundationOnly
    case ffmpegOnly
}

public struct ExtractedFrames: Sendable {
    public let frameURLs: [URL]
    public let width: Int
    public let height: Int
    public let backend: ExtractionBackend
}

/// Writes every Nth video frame as lossless 8-bit RGB TIFF `frame_00001.tif...` into a folder.
public struct VideoFrameExtractor: Sendable {
    private let tools: ToolLocator
    private let log: LogSink
    private let maxInFlightWrites: Int

    public init(tools: ToolLocator = .shared, log: @escaping LogSink = { _, _ in }, maxInFlightWrites: Int = 4) {
        self.tools = tools
        self.log = log
        self.maxInFlightWrites = max(1, maxInFlightWrites)
    }

    /// - Parameters:
    ///   - decimation: keep source frames 0, N, 2N... (like the ffmpeg `select` filter).
    ///   - progress: fraction 0...1 from an estimated frame count.
    public func extract(
        video: URL,
        into directory: URL,
        decimation: Int = 1,
        startSeconds: Double? = nil,
        endSeconds: Double? = nil,
        preference: ExtractionPreference = .automatic,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> ExtractedFrames {
        let decimation = max(1, decimation)
        try prepare(directory)
        progress(0)

        if preference != .ffmpegOnly {
            do {
                let r = try await extractWithAVFoundation(
                    video: video, directory: directory, decimation: decimation,
                    start: startSeconds, end: endSeconds, progress: progress)
                progress(1)
                return r
            } catch let failure as AVFailure {
                if preference == .avFoundationOnly {
                    throw StackAntError.extractionFailed("AVFoundation: \(failure.message)")
                }
                guard tools.ffmpeg != nil else {
                    throw StackAntError.extractionFailed(
                        "AVFoundation could not decode this file (\(failure.message)) and ffmpeg is not installed. "
                            + ToolLocator.installHint(for: "ffmpeg"))
                }
                log(.warning, "AVFoundation could not decode the video (\(failure.message)); falling back to ffmpeg")
                try prepare(directory)
            }
        }
        let r = try await extractWithFFmpeg(
            video: video, directory: directory, decimation: decimation,
            start: startSeconds, end: endSeconds, progress: progress)
        progress(1)
        return r
    }

    // MARK: shared

    static func frameName(_ n: Int) -> String { String(format: "frame_%05d.tif", n) }

    private func prepare(_ directory: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
            where name.hasPrefix("frame_") && name.hasSuffix(".tif") {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        } catch {
            throw StackAntError.extractionFailed("Cannot prepare frame folder: \(error.localizedDescription)")
        }
    }

    private struct AVFailure: Error {
        let message: String
    }

    // MARK: AVFoundation

    @concurrent
    private func extractWithAVFoundation(
        video: URL, directory: URL, decimation: Int, start: Double?, end: Double?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ExtractedFrames {
        let asset = AVURLAsset(url: video)
        let track: AVAssetTrack
        let transform: CGAffineTransform
        let fps: Float
        let duration: CMTime
        do {
            guard try await asset.load(.isReadable) else { throw AVFailure(message: "file is not readable") }
            guard let first = try await asset.loadTracks(withMediaType: .video).first else {
                throw AVFailure(message: "no video track")
            }
            track = first
            (transform, fps) = try await track.load(.preferredTransform, .nominalFrameRate)
            duration = try await asset.load(.duration)
        } catch let f as AVFailure {
            throw f
        } catch {
            throw AVFailure(message: error.localizedDescription)
        }

        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw AVFailure(message: error.localizedDescription) }
        let output = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw AVFailure(message: "cannot decode video track") }
        reader.add(output)

        let total = duration.seconds.isFinite ? duration.seconds : 0
        let from = max(0, start ?? 0)
        let to = min(end ?? total, total > 0 ? total : (end ?? .infinity))
        if start != nil || end != nil {
            let startT = CMTime(seconds: from, preferredTimescale: 600)
            let endT = to.isFinite ? CMTime(seconds: to, preferredTimescale: 600) : duration
            reader.timeRange = CMTimeRange(start: startT, end: endT)
        }
        let span = to.isFinite ? max(0, to - from) : total
        let estimated = max(1, Int((span * Double(fps)).rounded()))

        guard reader.startReading() else {
            throw AVFailure(message: reader.error?.localizedDescription ?? "cannot start reading")
        }
        let orientation = Orientation(transform)

        let frameURLs = LockedBox<[URL]>([])
        var size: (Int, Int)?
        var sourceIndex = 0
        var kept = 0
        let maxInFlight = maxInFlightWrites

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                var inFlight = 0
                while let sample = output.copyNextSampleBuffer() {
                    if Task.isCancelled { throw StackAntError.cancelled }
                    defer { sourceIndex += 1 }
                    guard sourceIndex % decimation == 0, let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }

                    guard let (bgra, w, h, bpr) = Self.copyBGRA(pixels) else {
                        throw AVFailure(message: "decoded frame \(sourceIndex) has no pixel data")
                    }
                    kept += 1
                    if size == nil { size = orientation.isIdentity ? (w, h) : orientation.outputSize(width: w, height: h) }
                    let url = directory.appendingPathComponent(Self.frameName(kept))
                    if inFlight >= maxInFlight {
                        try await group.next()
                        inFlight -= 1
                    }
                    inFlight += 1
                    group.addTask {
                        let packed = FrameCodec.packRGB(bgra: bgra, width: w, height: h, bytesPerRow: bpr, orientation: orientation)
                        try FrameCodec.writeTIFF(rgb: packed.rgb, width: packed.width, height: packed.height, to: url)
                        frameURLs.mutate { $0.append(url) }
                    }
                    progress(min(0.99, Double(sourceIndex + 1) / Double(estimated)))
                }
                try await group.waitForAll()
            }
        } catch is CancellationError {
            reader.cancelReading()
            throw StackAntError.cancelled
        } catch {
            reader.cancelReading()
            throw error
        }

        if reader.status == .failed {
            throw AVFailure(message: reader.error?.localizedDescription ?? "decoding failed")
        }
        guard let size, kept > 0 else { throw AVFailure(message: "no decodable frames") }
        let urls = frameURLs.value.sorted { $0.lastPathComponent < $1.lastPathComponent }
        return ExtractedFrames(frameURLs: urls, width: size.0, height: size.1, backend: .avFoundation)
    }

    private static func copyBGRA(_ pb: CVPixelBuffer) -> ([UInt8], Int, Int, Int)? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard let base = CVPixelBufferGetBaseAddress(pb), bpr >= w * 4 else { return nil }
        let bytes = [UInt8](unsafeUninitializedCapacity: bpr * h) { buf, count in
            if let dst = buf.baseAddress { memcpy(dst, base, bpr * h) }
            count = bpr * h
        }
        return (bytes, w, h, bpr)
    }

    // MARK: ffmpeg

    private func extractWithFFmpeg(
        video: URL, directory: URL, decimation: Int, start: Double?, end: Double?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> ExtractedFrames {
        guard let ffmpeg = tools.ffmpeg else {
            throw StackAntError.toolMissing(ToolLocator.installHint(for: "ffmpeg"))
        }
        let probed = await probeFrameCount(video)
        let expected: Int? = probed.map { decimation > 1 ? max(1, $0 / decimation) : $0 }

        let args = FFmpegCommand.arguments(
            video: video.path, decimation: decimation, startSeconds: start, endSeconds: end)
        log(.info, "ffmpeg " + args.map(FocusStackCommand.shellQuote).joined(separator: " "))
        let tail = LockedBox("")
        let log = self.log
        let result = try await ProcessRunner.run(
            executable: ffmpeg, arguments: args, workingDirectory: directory, environment: tools.environment()
        ) { line in
            tail.mutate { t in
                t += line + "\n"
                if t.count > 4096 { t = String(t.suffix(4096)) }
            }
            log(.info, line)
            if let n = FFmpegCommand.progressFrame(in: line), let expected, expected > 0 {
                progress(min(0.99, Double(n) / Double(expected)))
            }
        }
        guard result.succeeded else {
            let t = tail.value
            throw StackAntError.extractionFailed(
                result.terminatedBySignal ? "ffmpeg crashed:\n\(t.suffix(800))" : "ffmpeg exited with code \(result.exitCode):\n\(t)")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("frame_") && $0.hasSuffix(".tif") }
            .sorted()
        guard let firstName = names.first else { throw StackAntError.extractionFailed("ffmpeg produced no frames.") }
        let urls = names.map { directory.appendingPathComponent($0) }
        let dims = FolderLoader.imageSize(of: directory.appendingPathComponent(firstName)) ?? (0, 0)
        return ExtractedFrames(frameURLs: urls, width: dims.0, height: dims.1, backend: .ffmpeg)
    }

    private func probeFrameCount(_ video: URL) async -> Int? {
        guard let ffprobe = tools.ffprobe else { return nil }
        let lines = LockedBox<[String]>([])
        let result = try? await ProcessRunner.run(
            executable: ffprobe, arguments: FFmpegCommand.probeArguments(video.path),
            environment: tools.environment(), timeout: 15
        ) { line in lines.mutate { $0.append(line) } }
        guard let result, result.succeeded else { return nil }
        return FFmpegCommand.parseFrameCount(probeJSON: lines.value.joined(separator: "\n"))
    }
}
