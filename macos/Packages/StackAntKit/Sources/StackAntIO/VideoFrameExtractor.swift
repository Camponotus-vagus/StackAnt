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

/// Writes every Nth video frame as lossless (Deflate) 8-bit RGB TIFF `frame_00001.tif...` into a folder.
public struct VideoFrameExtractor: Sendable {
    private let tools: ToolLocator
    private let log: LogSink
    private let maxInFlightWrites: Int

    /// Deflate encoding dominates the per-frame cost, so the default keeps most cores writing.
    public init(
        tools: ToolLocator = .shared, log: @escaping LogSink = { _, _ in },
        maxInFlightWrites: Int = max(4, ProcessInfo.processInfo.activeProcessorCount - 2)
    ) {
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
        let decode: DecodePlan
        do {
            guard try await asset.load(.isReadable) else { throw AVFailure(message: "file is not readable") }
            guard let first = try await asset.loadTracks(withMediaType: .video).first else {
                throw AVFailure(message: "no video track")
            }
            track = first
            let formats: [CMFormatDescription]
            (transform, fps, formats) = try await track.load(.preferredTransform, .nominalFrameRate, .formatDescriptions)
            duration = try await asset.load(.duration)
            decode = Self.decodePlan(for: formats.first)
        } catch let f as AVFailure {
            throw f
        } catch {
            throw AVFailure(message: error.localizedDescription)
        }

        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw AVFailure(message: error.localizedDescription) }
        let output = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: decode.pixelFormat])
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
        if let matrix = decode.matrix {
            log(.info, "AVFoundation: \(matrix.standard.rawValue) \(matrix.fullRange ? "full" : "limited") range"
                + (decode.tagged ? "" : " (untagged; FFmpeg's default)"))
        }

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

                    guard let frame = Self.copyFrame(pixels, matrix: decode.matrix) else {
                        throw AVFailure(message: "decoded frame \(sourceIndex) has no pixel data")
                    }
                    let (w, h) = (frame.width, frame.height)
                    kept += 1
                    if size == nil { size = orientation.isIdentity ? (w, h) : orientation.outputSize(width: w, height: h) }
                    let url = directory.appendingPathComponent(Self.frameName(kept))
                    if inFlight >= maxInFlight {
                        try await group.next()
                        inFlight -= 1
                    }
                    inFlight += 1
                    group.addTask {
                        let packed = frame.rgb(orientation: orientation)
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

    struct DecodePlan: Sendable {
        let pixelFormat: OSType
        /// nil: decode to BGRA and let AVFoundation convert.
        let matrix: YCbCrMatrix?
        let tagged: Bool
    }

    /// 8-bit 4:2:0 codecs are read as raw Y'CbCr and converted here exactly like FFmpeg: the
    /// file's matrix and range tags when present, else BT.601 limited range (FFmpeg's default for
    /// untagged video; AVFoundation would assume BT.709 for HD and come out ~0.8 levels darker).
    /// Primaries and transfer are not converted, as in FFmpeg's rgb24 output.
    static func decodePlan(for format: CMFormatDescription?) -> DecodePlan {
        let bgra = DecodePlan(pixelFormat: kCVPixelFormatType_32BGRA, matrix: nil, tagged: false)
        guard let format else { return bgra }
        let yuv420Codecs: Set<FourCharCode> = [
            kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kCMVideoCodecType_MPEG4Video,
            kCMVideoCodecType_MPEG2Video, kCMVideoCodecType_MPEG1Video,
        ]
        guard yuv420Codecs.contains(CMFormatDescriptionGetMediaSubType(format)) else { return bgra }
        let ext = { (key: CFString) in CMFormatDescriptionGetExtension(format, extensionKey: key) }
        if let depth = ext(kCMFormatDescriptionExtension_BitsPerComponent) as? Int, depth > 8 { return bgra }

        let tag = ext(kCMFormatDescriptionExtension_YCbCrMatrix) as? String
        let known: [(CFString, YCbCrMatrix.Standard)] = [
            (kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4, .bt601),
            (kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2, .bt709),
            (kCMFormatDescriptionYCbCrMatrix_ITU_R_2020, .bt2020),
            (kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995, .smpte240M),
        ]
        let standard = tag.map { t in known.first { ($0.0 as String) == t }?.1 } ?? .bt601
        guard let standard else { return bgra }
        let fullRange = (ext(kCMFormatDescriptionExtension_FullRangeVideo) as? Bool) ?? false
        return DecodePlan(
            pixelFormat: fullRange
                ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            matrix: YCbCrMatrix(standard: standard, fullRange: fullRange),
            tagged: tag != nil)
    }

    /// A decoded frame copied out of its pixel buffer, so the buffer can go back to the decoder.
    struct CopiedFrame: Sendable {
        enum Pixels: Sendable {
            case bgra([UInt8], bytesPerRow: Int)
            case yuv420(luma: [UInt8], lumaBytesPerRow: Int, chroma: [UInt8], chromaBytesPerRow: Int, YCbCrMatrix)
        }
        let pixels: Pixels
        let width: Int
        let height: Int

        func rgb(orientation: Orientation) -> (rgb: [UInt8], width: Int, height: Int) {
            switch pixels {
            case .bgra(let bgra, let bpr):
                return FrameCodec.packRGB(bgra: bgra, width: width, height: height, bytesPerRow: bpr, orientation: orientation)
            case .yuv420(let luma, let lbpr, let chroma, let cbpr, let matrix):
                let rgb = luma.withUnsafeBytes { l in
                    chroma.withUnsafeBytes { c in
                        FrameCodec.rgb(luma: l, lumaBytesPerRow: lbpr, chroma: c, chromaBytesPerRow: cbpr,
                                       width: width, height: height, matrix: matrix)
                    }
                }
                if orientation.isIdentity { return (rgb, width, height) }
                return FrameCodec.packRGB(rgb, width: width, height: height, bytesPerRow: width * 3,
                                          bytesPerPixel: 3, rgbOffsets: (0, 1, 2), orientation: orientation)
            }
        }
    }

    static func copyFrame(_ pb: CVPixelBuffer, matrix: YCbCrMatrix?) -> CopiedFrame? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return nil }

        func copy(_ base: UnsafeMutableRawPointer, _ bytes: Int) -> [UInt8] {
            [UInt8](unsafeUninitializedCapacity: bytes) { buf, count in
                if let dst = buf.baseAddress { memcpy(dst, base, bytes) }
                count = bytes
            }
        }
        if let matrix, CVPixelBufferIsPlanar(pb), CVPixelBufferGetPlaneCount(pb) == 2 {
            let lbpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let cbpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let ch = (h + 1) / 2
            guard let l = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1),
                  lbpr >= w, cbpr >= (w + 1) / 2 * 2,
                  CVPixelBufferGetHeightOfPlane(pb, 0) >= h, CVPixelBufferGetHeightOfPlane(pb, 1) >= ch
            else { return nil }
            return CopiedFrame(
                pixels: .yuv420(luma: copy(l, lbpr * h), lumaBytesPerRow: lbpr,
                                chroma: copy(c, cbpr * ch), chromaBytesPerRow: cbpr, matrix),
                width: w, height: h)
        }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard !CVPixelBufferIsPlanar(pb), let base = CVPixelBufferGetBaseAddress(pb), bpr >= w * 4 else { return nil }
        return CopiedFrame(pixels: .bgra(copy(base, bpr * h), bytesPerRow: bpr), width: w, height: h)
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
            if !result.terminatedBySignal, let reason = FFmpegCommand.openFailureReason(in: t) {
                throw StackAntError.unreadableInput(reason)
            }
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
