import CoreGraphics
import Foundation
import ImageIO
import StackAntCore
import Testing
import UniformTypeIdentifiers
@testable import StackAntEngine

@Suite struct ImageFileTests {
    private func gradientImage(width: Int, height: Int) -> RGBImage {
        var px = [Float](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 3
                px[i] = Float(x) / Float(width - 1)
                px[i + 1] = Float(y) / Float(height - 1)
                px[i + 2] = Float((x * 7 + y * 3) % 101) / 100
            }
        }
        return RGBImage(width: width, height: height, pixels: px)
    }

    @Test func sixteenBitTIFFRoundTripsToWithinOneCode() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = gradientImage(width: 37, height: 23)
        let url = dir.appendingPathComponent("a.tif")
        try ImageFile.save16BitTIFF(image, to: url)
        let (loaded, sixteen) = try ImageFile.loadWithDepth(url)
        #expect(sixteen)
        #expect(loaded.width == 37 && loaded.height == 23)
        #expect(TestSupport.maxAbsDiff(loaded.pixels, image.pixels) <= 1.0 / 65535 + 1e-7)
    }

    @Test func eightBitTIFFRoundTripsToWithinOneCode() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let image = gradientImage(width: 41, height: 19)
        let url = dir.appendingPathComponent("a.tif")
        try ImageFile.save8BitTIFF(image, to: url)
        let (loaded, sixteen) = try ImageFile.loadWithDepth(url)
        #expect(!sixteen)
        #expect(TestSupport.maxAbsDiff(loaded.pixels, image.pixels) <= 0.5 / 255 + 1e-6)
    }

    @Test func tiffWriteReplacesExistingFileAndCreatesDirectories() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("nested/deeper/out.tif")
        try ImageFile.save16BitTIFF(gradientImage(width: 8, height: 8), to: url)
        try ImageFile.save16BitTIFF(RGBImage(width: 4, height: 4, fill: 0.5), to: url)
        let loaded = try ImageFile.load(url)
        #expect(loaded.width == 4)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(leftovers == ["out.tif"])
    }

    private func writeWithImageIO(_ cg: CGImage, type: UTType, to url: URL) throws {
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func makeCG(width: Int, height: Int, bits: Int, space: CGColorSpace, info: CGBitmapInfo,
                        components: Int, fill: (Int, Int, Int) -> UInt16) throws -> CGImage {
        let bytesPer = bits / 8
        var data = Data(count: width * height * components * bytesPer)
        data.withUnsafeMutableBytes { raw in
            for y in 0..<height {
                for x in 0..<width {
                    for c in 0..<components {
                        let v = fill(x, y, c)
                        let o = ((y * width + x) * components + c) * bytesPer
                        if bits == 8 { raw[o] = UInt8(v) } else {
                            raw.storeBytes(of: v.littleEndian, toByteOffset: o, as: UInt16.self)
                        }
                    }
                }
            }
        }
        let provider = try #require(CGDataProvider(data: data as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * components,
                                    bytesPerRow: width * components * bytesPer, space: space, bitmapInfo: info,
                                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    @Test func rawSamplesAreNotColourManaged() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 8-bit RGB PNG tagged with a wide-gamut profile: values must come back untouched.
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let cg = try makeCG(width: 16, height: 12, bits: 8, space: p3,
                            info: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), components: 4) { x, y, c in
            c == 3 ? 255 : UInt16((x * 13 + y * 29 + c * 61) % 256)
        }
        let url = dir.appendingPathComponent("p3.png")
        try writeWithImageIO(cg, type: .png, to: url)
        let loaded = try ImageFile.load(url)
        for y in 0..<12 {
            for x in 0..<16 {
                for c in 0..<3 {
                    let expected = Float((x * 13 + y * 29 + c * 61) % 256) / 255
                    #expect(abs(loaded.pixels[(y * 16 + x) * 3 + c] - expected) < 1e-6)
                }
            }
        }
    }

    @Test func sixteenBitPNGKeepsFullPrecision() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let cg = try makeCG(width: 10, height: 9, bits: 16, space: srgb,
                            info: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue),
                            components: 3) { x, y, c in UInt16((x * 6151 + y * 911 + c * 20011) % 65536) }
        let url = dir.appendingPathComponent("deep.png")
        try writeWithImageIO(cg, type: .png, to: url)
        let (loaded, sixteen) = try ImageFile.loadWithDepth(url)
        #expect(sixteen)
        for y in 0..<9 {
            for x in 0..<10 {
                for c in 0..<3 {
                    let expected = Float((x * 6151 + y * 911 + c * 20011) % 65536) / 65535
                    #expect(abs(loaded.pixels[(y * 10 + x) * 3 + c] - expected) < 2e-6)
                }
            }
        }
    }

    @Test func grayAndRGBAImagesLoadAsRGB() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gray = try makeCG(width: 7, height: 5, bits: 8, space: CGColorSpaceCreateDeviceGray(),
                              info: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue), components: 1) { x, y, _ in
            UInt16(x * 30 + y)
        }
        let grayURL = dir.appendingPathComponent("g.png")
        try writeWithImageIO(gray, type: .png, to: grayURL)
        let g = try ImageFile.load(grayURL)
        #expect(abs(g.pixels[(2 * 7 + 3) * 3 + 1] - Float(3 * 30 + 2) / 255) < 1e-6)
        #expect(g.pixels[(2 * 7 + 3) * 3] == g.pixels[(2 * 7 + 3) * 3 + 2])

        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let rgba = try makeCG(width: 6, height: 4, bits: 8, space: srgb,
                              info: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), components: 4) { x, y, c in
            c == 3 ? 255 : UInt16(10 + x * 20 + y * 3 + c * 50)
        }
        let rgbaURL = dir.appendingPathComponent("a.png")
        try writeWithImageIO(rgba, type: .png, to: rgbaURL)
        let r = try ImageFile.load(rgbaURL)
        let i = (3 * 6 + 4) * 3
        #expect(abs(r.pixels[i] - Float(10 + 80 + 9 + 0) / 255) < 1e-6)
        #expect(abs(r.pixels[i + 2] - Float(10 + 80 + 9 + 100) / 255) < 1e-6)
    }

    @Test func jpegLoadsApproximately() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let cg = try makeCG(width: 32, height: 32, bits: 8, space: srgb,
                            info: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), components: 4) { x, y, c in
            c == 3 ? 255 : UInt16(60 + c * 40 + x * 2)
        }
        let url = dir.appendingPathComponent("a.jpg")
        try writeWithImageIO(cg, type: .jpeg, to: url)
        let (loaded, sixteen) = try ImageFile.loadWithDepth(url)
        #expect(!sixteen)
        let i = (16 * 32 + 16) * 3
        #expect(abs(loaded.pixels[i] - Float(60 + 32) / 255) < 0.03)
    }

    @Test func unreadableFilesThrow() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let junk = dir.appendingPathComponent("junk.tif")
        try Data("not an image".utf8).write(to: junk)
        #expect(throws: StackAntError.self) { try ImageFile.load(junk) }
        #expect(throws: StackAntError.self) { try ImageFile.load(dir.appendingPathComponent("missing.tif")) }
        #expect(Sharpness.laplacianVariance(url: junk) == nil)
        #expect(ImageFile.thumbnail(junk, maxPixels: 64) == nil)
    }

    @Test func nonASCIIPathsWork() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("José Müller 蟻.tif")
        try ImageFile.save16BitTIFF(RGBImage(width: 5, height: 5, fill: 0.25), to: url)
        #expect(try ImageFile.load(url).width == 5)
    }

    @Test func loadGrayAreaAveragesDown() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("flat.tif")
        try ImageFile.save16BitTIFF(RGBImage(width: 400, height: 200, fill: 0.5), to: url)
        let g = try ImageFile.loadGray(url, maxEdge: 100)
        #expect(g.width == 100 && g.height == 50)
        #expect(abs(g.pixels[1234] - 0.5) < 1e-5)
        let full = try ImageFile.loadGray(url, maxEdge: 1000)
        #expect(full.width == 400)
    }

    @Test func thumbnailRespectsLongEdge() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("t.tif")
        try ImageFile.save8BitTIFF(gradientImage(width: 300, height: 150), to: url)
        let thumb = try #require(ImageFile.thumbnail(url, maxPixels: 100))
        #expect(max(thumb.width, thumb.height) == 100)
    }

    @Test func thumbnailOfSixteenBitTIFFWorks() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("deep.tif")
        try ImageFile.save16BitTIFF(gradientImage(width: 120, height: 80), to: url)
        let thumb = try #require(ImageFile.thumbnail(url, maxPixels: 60))
        #expect(thumb.width == 60 && thumb.height == 40)
    }

    @Test func cgImageFromRGBDownscalesAndKeepsAspect() {
        let cg = ImageFile.cgImage(from: gradientImage(width: 200, height: 100), maxPixels: 50)
        #expect(cg.width == 50 && cg.height == 25)
        let full = ImageFile.cgImage(from: gradientImage(width: 20, height: 10), maxPixels: 800)
        #expect(full.width == 20)
    }
}

@Suite struct SharpnessTests {
    private func patternPlanes(width: Int, height: Int) -> [Plane] {
        let planes = (0..<3).map { _ in Plane(width: width, height: height, zero: false) }
        for y in 0..<height {
            for x in 0..<width {
                planes[0].p[y * width + x] = Float((x * 7 + y * 3) % 256) / 255
                planes[1].p[y * width + x] = Float((x * x / 5 + y * 13) % 256) / 255
                planes[2].p[y * width + x] = Float(((x ^ y) * 5) % 256) / 255
            }
        }
        return planes
    }

    /// Reference values come from frame_filter.score_image (cv2 4.13) on the same pixels.
    @Test func matchesPythonScoreImage() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("pattern.tif")
        try TestSupport.writeFrame(patternPlanes(width: 700, height: 500), to: url, bits: 8)
        let full = try #require(Sharpness.laplacianVariance(url: url, maxEdge: 4000))
        #expect(abs(full - 18050.236328125) / 18050.236328125 < 1e-4)
        // The resized variants of this pattern are aliasing-dominated, so allow rounding differences.
        let resized = try #require(Sharpness.laplacianVariance(url: url, maxEdge: 512))
        #expect(abs(resized - 7002.35205078125) / 7002.35205078125 < 0.02, "got \(resized)")
        let small = try #require(Sharpness.laplacianVariance(url: url, maxEdge: 200))
        #expect(abs(small - 6419.72412109375) / 6419.72412109375 < 0.02, "got \(small)")
    }

    @Test func sharperImageScoresHigher() throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sharp = TestSupport.rgbTexture(width: 320, height: 240, seed: 5)
        let soft = sharp.map { TestSupport.blurred($0, radius: 2) }
        let a = dir.appendingPathComponent("a.tif"), b = dir.appendingPathComponent("b.tif")
        try TestSupport.writeFrame(sharp, to: a, bits: 8)
        try TestSupport.writeFrame(soft, to: b, bits: 8)
        let sa = try #require(Sharpness.laplacianVariance(url: a)), sb = try #require(Sharpness.laplacianVariance(url: b))
        #expect(sa > sb * 2)
    }

    @Test func scoreRunsConcurrentlyKeepsOrderAndFlagsUnreadable() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for i in 0..<12 {
            let url = dir.appendingPathComponent(String(format: "f_%02d.tif", i))
            let planes = TestSupport.rgbTexture(width: 160, height: 120, seed: 3)
            let blurred = i == 0 ? planes : planes.map { TestSupport.blurred($0, radius: min(i, 6)) }
            try TestSupport.writeFrame(blurred, to: url, bits: 8)
            urls.append(url)
        }
        let bad = dir.appendingPathComponent("bad.tif")
        try Data("x".utf8).write(to: bad)
        urls.insert(bad, at: 5)
        let lastFraction = Box<Double>(0)
        let scores = try await Sharpness.score(urls: urls) { lastFraction.value = max(lastFraction.value, $0.fraction) }
        #expect(scores.count == 13)
        #expect(scores.map(\.index) == Array(0..<13))
        #expect(scores[5].score == nil)
        #expect(scores[0].path == urls[0].path)
        let valid = scores.compactMap(\.score)
        #expect(valid.count == 12)
        #expect(scores[0].score! > scores[12].score!)
        #expect(lastFraction.value == 1)
    }

    @Test func scoreHonoursCancellation() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("f.tif")
        try TestSupport.writeFrame(TestSupport.rgbTexture(width: 64, height: 64, seed: 1), to: url, bits: 8)
        let task = Task { try await Sharpness.score(urls: Array(repeating: url, count: 400)) { _ in } }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch let error as StackAntError {
            guard case .cancelled = error else { Issue.record("wrong error \(error)"); return }
        }
    }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T
    init(_ value: T) { stored = value }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
