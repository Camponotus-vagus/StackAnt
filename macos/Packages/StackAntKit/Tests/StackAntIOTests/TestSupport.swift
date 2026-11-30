import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum TestSupport {
    static func scratchDir(_ name: String = "t") throws -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("stackant_iotest_\(name)_\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Writes a BGRA video: frame i is a flat gray of level `i * 8`, with a red square in the
    /// top-left corner so rotation can be verified.
    static func makeVideo(
        at url: URL, frames: Int = 30, width: Int = 320, height: Int = 240,
        transform: CGAffineTransform = .identity
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.95],
        ])
        input.transform = transform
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
            let buf = pb!
            CVPixelBufferLockBaseAddress(buf, [])
            let base = CVPixelBufferGetBaseAddress(buf)!.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            let level = UInt8(min(255, i * 8))
            for y in 0..<height {
                for x in 0..<width {
                    let p = base + y * bpr + x * 4
                    let red = x < 60 && y < 40
                    p[0] = red ? 0 : level; p[1] = red ? 0 : level; p[2] = red ? 255 : level; p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            adaptor.append(buf, withPresentationTime: CMTime(value: Int64(i), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// RGBA8 pixels of the first image in a file.
    static func readRGBA(_ url: URL) throws -> (w: Int, h: Int, px: [UInt8]) {
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let img = CGImageSourceCreateImageAtIndex(src, 0, nil)!
        let w = img.width, h = img.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, px)
    }

    static func pixel(_ img: (w: Int, h: Int, px: [UInt8]), _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let i = (y * img.w + x) * 4
        return (Int(img.px[i]), Int(img.px[i + 1]), Int(img.px[i + 2]))
    }

    /// 16-bit RGB TIFF whose pixel (x, y) channels are given by `value`.
    static func write16BitTIFF(_ url: URL, width: Int, height: Int, value: (Int, Int, Int) -> UInt16) throws {
        var data = Data(count: width * height * 6)
        data.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt16.self)
            for y in 0..<height { for x in 0..<width { for c in 0..<3 {
                p[(y * width + x) * 3 + c] = value(x, y, c).littleEndian
            } } }
        }
        let provider = CGDataProvider(data: data as CFData)!
        let img = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 48, bytesPerRow: width * 6,
                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                          provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        precondition(CGImageDestinationFinalize(dest))
    }
}
