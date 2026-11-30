import CoreMedia
import CoreVideo
import Foundation
import CoreGraphics
import ImageIO
import StackAntCore
import Testing
@testable import StackAntIO

@Suite struct ColourTests {
    /// Reference values from FFmpeg's arm64 yuv420p -> rgb24 kernel (bit-exact on real videos).
    @Test func fixedPointMatchesFFmpeg() {
        let bt601: [(UInt8, UInt8, UInt8, [UInt8])] = [
            (16, 128, 128, [0, 0, 0]), (235, 128, 128, [255, 255, 255]), (184, 128, 128, [196, 196, 196]),
            (81, 90, 240, [254, 0, 0]), (145, 54, 34, [0, 255, 1]), (0, 0, 255, [184, 0, 0]),
            (100, 140, 120, [85, 99, 122]), (128, 110, 150, [165, 119, 94]), (60, 135, 125, [46, 50, 65]),
            (200, 120, 131, [219, 215, 198]),
        ]
        let bt709: [(UInt8, UInt8, UInt8, [UInt8])] = [
            (128, 110, 150, [169, 122, 92]), (60, 135, 125, [46, 51, 66]), (200, 120, 131, [219, 214, 197]),
        ]
        for (standard, cases) in [(YCbCrMatrix.Standard.bt601, bt601), (.bt709, bt709)] {
            let matrix = YCbCrMatrix(standard: standard, fullRange: false)
            for (y, cb, cr, expected) in cases {
                let rgb = Self.convert(width: 2, height: 2, luma: [y, y, y, y], chroma: [cb, cr], matrix: matrix)
                #expect(Array(rgb[0..<3]) == expected, "\(standard) Y\(y) Cb\(cb) Cr\(cr)")
                #expect(Array(rgb[9..<12]) == expected)
            }
        }
    }

    @Test func fullRangeKeepsLumaUnscaled() {
        let m = YCbCrMatrix(standard: .bt601, fullRange: true)
        for y: UInt8 in [0, 1, 77, 128, 254, 255] {
            #expect(Self.convert(width: 1, height: 1, luma: [y], chroma: [128, 128], matrix: m) == [y, y, y])
        }
    }

    @Test func chromaIsSharedByEach2x2Block() {
        // 3x3: odd sizes use the last chroma sample for the extra row and column
        let luma: [UInt8] = Array(repeating: 128, count: 9)
        let chroma: [UInt8] = [128, 200, 60, 128, 128, 128, 90, 90]
        let rgb = Self.convert(width: 3, height: 3, luma: luma, chroma: chroma, matrix: .init(standard: .bt601, fullRange: false), chromaBytesPerRow: 4)
        func px(_ x: Int, _ y: Int) -> [UInt8] { Array(rgb[(y * 3 + x) * 3..<(y * 3 + x) * 3 + 3]) }
        #expect(px(0, 0) == px(1, 1) && px(0, 0) != px(2, 0))
        #expect(px(2, 0) == px(2, 1))
        #expect(px(0, 2) == px(1, 2) && px(2, 2) != px(0, 2))
    }

    @Test func decodePlanReadsTags() throws {
        func format(_ ext: [CFString: Any], codec: CMVideoCodecType = kCMVideoCodecType_H264) throws -> CMFormatDescription {
            var f: CMFormatDescription?
            let status = CMVideoFormatDescriptionCreate(
                allocator: nil, codecType: codec, width: 64, height: 64, extensions: ext as CFDictionary,
                formatDescriptionOut: &f)
            try #require(status == noErr)
            return try #require(f)
        }
        let untagged = VideoFrameExtractor.decodePlan(for: try format([:]))
        #expect(untagged.matrix == YCbCrMatrix(standard: .bt601, fullRange: false) && !untagged.tagged)
        #expect(untagged.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        let hd = VideoFrameExtractor.decodePlan(for: try format([
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
            kCMFormatDescriptionExtension_FullRangeVideo: true,
        ]))
        #expect(hd.matrix == YCbCrMatrix(standard: .bt709, fullRange: true) && hd.tagged)
        #expect(hd.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)

        let tenBit = VideoFrameExtractor.decodePlan(for: try format(
            [kCMFormatDescriptionExtension_BitsPerComponent: 10], codec: kCMVideoCodecType_HEVC))
        #expect(tenBit.matrix == nil && tenBit.pixelFormat == kCVPixelFormatType_32BGRA)
        let prores = VideoFrameExtractor.decodePlan(for: try format([:], codec: kCMVideoCodecType_AppleProRes422))
        #expect(prores.matrix == nil)
    }

    // MARK: against ffmpeg

    static let ffmpegAvailable = ToolLocator.shared.ffmpeg != nil

    /// Untagged H.264 (like the focus-pull videos): AVFoundation frames must match ffmpeg's rgb24
    /// frames, which assume BT.601 limited range.
    @Test(.enabled(if: ffmpegAvailable), arguments: [
        [String](),
        ["-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv"],
    ])
    func avFoundationMatchesFFmpeg(tags: [String]) async throws {
        let d = try TestSupport.scratchDir("colour")
        defer { try? FileManager.default.removeItem(at: d) }
        let video = d.appendingPathComponent("v.mp4")
        let ffmpeg = try #require(ToolLocator.shared.ffmpeg)
        let gen = try await ProcessRunner.run(
            executable: ffmpeg,
            arguments: ["-hide_banner", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=10:duration=1",
                        "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "12"] + tags + [video.path],
            onLine: { _ in })
        try #require(gen.succeeded)

        let av = try await VideoFrameExtractor().extract(video: video, into: d.appendingPathComponent("av"), preference: .avFoundationOnly)
        let ff = try await VideoFrameExtractor().extract(video: video, into: d.appendingPathComponent("ff"), preference: .ffmpegOnly)
        #expect(av.frameURLs.count == ff.frameURLs.count)
        for (a, f) in zip(av.frameURLs, ff.frameURLs) {
            let (mad, bias) = try Self.difference(a, f)
            #expect(mad < 0.25, "\(a.lastPathComponent): mean abs diff \(mad)")
            #expect(bias.allSatisfy { abs($0) < 0.15 }, "\(a.lastPathComponent): channel bias \(bias)")
        }
    }

    // MARK: helpers

    static func convert(
        width: Int, height: Int, luma: [UInt8], chroma: [UInt8], matrix: YCbCrMatrix, chromaBytesPerRow: Int? = nil
    ) -> [UInt8] {
        luma.withUnsafeBytes { l in
            chroma.withUnsafeBytes { c in
                FrameCodec.rgb(luma: l, lumaBytesPerRow: width, chroma: c,
                               chromaBytesPerRow: chromaBytesPerRow ?? (width + 1) / 2 * 2,
                               width: width, height: height, matrix: matrix)
            }
        }
    }

    /// Packed 8-bit RGB samples exactly as stored (no colour management).
    static func rawRGB(_ url: URL) throws -> (w: Int, h: Int, rgb: [UInt8]) {
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        try #require(img.bitsPerComponent == 8)
        let data = try #require(img.dataProvider?.data) as Data
        let bpp = img.bitsPerPixel / 8
        let first = img.alphaInfo == .first || img.alphaInfo == .noneSkipFirst || img.alphaInfo == .premultipliedFirst ? 1 : 0
        var rgb = [UInt8](repeating: 0, count: img.width * img.height * 3)
        for y in 0..<img.height {
            for x in 0..<img.width {
                for c in 0..<3 { rgb[(y * img.width + x) * 3 + c] = data[y * img.bytesPerRow + x * bpp + first + c] }
            }
        }
        return (img.width, img.height, rgb)
    }

    static func difference(_ a: URL, _ b: URL) throws -> (mad: Double, bias: [Double]) {
        let x = try rawRGB(a), y = try rawRGB(b)
        try #require(x.w == y.w && x.h == y.h)
        var abs = 0, sum = [0, 0, 0]
        for i in 0..<x.rgb.count {
            let d = Int(x.rgb[i]) - Int(y.rgb[i])
            abs += Swift.abs(d)
            sum[i % 3] += d
        }
        let n = Double(x.w * x.h)
        return (Double(abs) / (n * 3), sum.map { Double($0) / n })
    }
}

@Suite struct FrameTIFFTests {
    /// Smooth gradient plus mild noise, like a defocused video frame.
    static func frame(_ w: Int, _ h: Int) -> [UInt8] {
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        var seed: UInt32 = 12345
        for y in 0..<h { for x in 0..<w { for c in 0..<3 {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            rgb[(y * w + x) * 3 + c] = UInt8(truncatingIfNeeded: (x + y * 2) / 4 + c * 40 + Int(seed >> 31))
        } } }
        return rgb
    }

    @Test(arguments: [(320, 240), (97, 65), (5, 1), (1, 130)])
    func roundTripsLosslesslyThroughImageIO(size: (Int, Int)) throws {
        let (w, h) = size
        let d = try TestSupport.scratchDir("tiffw")
        defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("f.tif")
        let rgb = Self.frame(w, h)
        try FrameCodec.writeTIFF(rgb: rgb, width: w, height: h, to: url)
        let back = try ColourTests.rawRGB(url)
        #expect(back.w == w && back.h == h)
        #expect(back.rgb == rgb)
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let tiff = try #require(props[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        #expect(tiff[kCGImagePropertyTIFFCompression] as? Int == 8)
        let image = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        #expect(image.colorSpace?.name == CGColorSpace.sRGB)
        #expect(FolderLoader.imageSize(of: url)?.width == w)
    }

    @Test func compressesVideoLikeFrames() throws {
        let d = try TestSupport.scratchDir("tiffsize")
        defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("f.tif")
        let (w, h) = (640, 360)
        try FrameCodec.writeTIFF(rgb: Self.frame(w, h), width: w, height: h, to: url)
        let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        #expect(size < w * h * 3 / 2, "\(size) bytes for \(w * h * 3) raw")
    }
}
