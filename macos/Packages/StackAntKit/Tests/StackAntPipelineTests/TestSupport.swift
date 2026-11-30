import AVFoundation
import Foundation
import StackAntCore
import StackAntEngine

enum TestSupport {
    static func scratchDir(_ name: String = "t") throws -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("stackant_pipetest_\(name)_\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Deterministic value noise in 0...1 with 2-pixel cells.
    private static func noise(_ x: Int, _ y: Int, _ c: Int) -> Float {
        var h = UInt32(truncatingIfNeeded: (x / 2) &* 73856093 ^ (y / 2) &* 19349663 ^ c &* 83492791)
        h ^= h >> 13; h = h &* 0x5bd1e995; h ^= h >> 15
        return Float(h & 0xFFFF) / 65535
    }

    static func texture(width: Int, height: Int) -> RGBImage {
        var px = [Float](repeating: 0, count: width * height * 3)
        for y in 0..<height { for x in 0..<width { for c in 0..<3 {
            px[(y * width + x) * 3 + c] = noise(x, y, c)
        } } }
        return RGBImage(width: width, height: height, pixels: px)
    }

    /// Separable box blur with clamped borders.
    static func blurred(_ image: RGBImage, radius: Int) -> RGBImage {
        guard radius > 0 else { return image }
        let w = image.width, h = image.height
        var tmp = image.pixels, out = image.pixels
        let span = Float(2 * radius + 1)
        for y in 0..<h { for x in 0..<w { for c in 0..<3 {
            var sum: Float = 0
            for d in -radius...radius { sum += image.pixels[(y * w + min(max(x + d, 0), w - 1)) * 3 + c] }
            tmp[(y * w + x) * 3 + c] = sum / span
        } } }
        for y in 0..<h { for x in 0..<w { for c in 0..<3 {
            var sum: Float = 0
            for d in -radius...radius { sum += tmp[(min(max(y + d, 0), h - 1) * w + x) * 3 + c] }
            out[(y * w + x) * 3 + c] = sum / span
        } } }
        return RGBImage(width: w, height: h, pixels: out)
    }

    /// Frame k keeps the k-th horizontal band sharp and blurs the rest, like one step of a focus pull.
    /// With `softFrames` the folder also gets fully blurred frames the filter should reject.
    @discardableResult
    static func writeFocusFolder(_ folder: URL, bands: Int = 8, softFrames: Int = 1, width: Int = 128, height: Int = 96) throws -> [URL] {
        let base = texture(width: width, height: height)
        let soft = blurred(base, radius: 3)
        var urls: [URL] = []
        for k in 0..<bands {
            var frame = soft
            let y0 = k * height / bands, y1 = (k + 1) * height / bands
            for y in y0..<y1 { for i in 0..<(width * 3) { frame.pixels[y * width * 3 + i] = base.pixels[y * width * 3 + i] } }
            let url = folder.appendingPathComponent(String(format: "frame_%03d.tif", k))
            try ImageFile.save8BitTIFF(frame, to: url)
            urls.append(url)
        }
        let verySoft = blurred(base, radius: 8)
        for k in 0..<softFrames {
            let url = folder.appendingPathComponent(String(format: "frame_%03d.tif", bands + k))
            try ImageFile.save8BitTIFF(verySoft, to: url)
            urls.append(url)
        }
        return urls
    }

    /// A small H.264 clip: moving bars over a gradient, so the file decodes into distinct frames.
    static func makeVideo(at url: URL, frames: Int = 10, width: Int = 320, height: Int = 240) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
            guard let buf = pb else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(buf, [])
            let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            for y in 0..<height {
                for x in 0..<width {
                    let p = base + y * bpr + x * 4
                    let bar = ((x + i * 4) / 16) % 2 == 0
                    p[0] = UInt8((x * 255) / width); p[1] = bar ? 220 : 40; p[2] = UInt8((y * 255) / height); p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            adaptor.append(buf, withPresentationTime: CMTime(value: Int64(i), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
