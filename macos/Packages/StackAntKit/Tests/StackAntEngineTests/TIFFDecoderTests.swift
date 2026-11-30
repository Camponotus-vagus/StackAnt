import CoreGraphics
import Foundation
import Testing
@testable import StackAntEngine

@Suite struct TIFFDecoderTests {
    private static func fnv(_ bytes: [UInt8]) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in bytes { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        let hex = String(h, radix: 16)
        return "fnv:" + String(repeating: "0", count: 16 - hex.count) + hex
    }

    /// Decoded planes quantised back to the file's integer samples, RGB interleaved (or gray).
    private static func samples(_ planes: [Plane], channels: Int, bits: Int) -> [UInt8] {
        let scale: Float = bits == 16 ? 65535 : 255
        var out = [UInt8]()
        for i in 0..<planes[0].count {
            for c in 0..<channels {
                let v = Int((planes[c].p[i] * scale).rounded())
                if bits == 16 {
                    out.append(UInt8(v & 0xFF))
                    out.append(UInt8(v >> 8))
                } else {
                    out.append(UInt8(v))
                }
            }
        }
        return out
    }

    /// libtiff (and so cv2) reads the bottom-right block of a 4x4-subsampled image whose width is a
    /// multiple of 4 as zeros (green garbage); that block is not compared.
    private static let cv2CorruptsLastBlock: Set<String> = ["ycc410_full_lzw"]

    private static func matches(_ actual: [UInt8], _ expected: String, fixture: TIFFFixtures.Fixture) -> Bool {
        if expected.hasPrefix("fnv:") { return fnv(actual) == expected }
        guard var wanted = Data(base64Encoded: expected).map({ [UInt8]($0) }), wanted.count == actual.count else {
            return false
        }
        var got = actual
        if cv2CorruptsLastBlock.contains(fixture.name) {
            let bytesPerPixel = actual.count / (fixture.width * fixture.height)
            for y in (fixture.height - 4)..<fixture.height {
                for x in (fixture.width - 4)..<fixture.width {
                    for b in 0..<bytesPerPixel {
                        let i = (y * fixture.width + x) * bytesPerPixel + b
                        wanted[i] = 0
                        got[i] = 0
                    }
                }
            }
        }
        return got == wanted
    }

    private static func write(_ fixture: TIFFFixtures.Fixture, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("\(fixture.name).tif")
        try #require(Data(base64Encoded: fixture.tiff)).write(to: url)
        return url
    }

    @Test(arguments: TIFFFixtures.all.map(\.name))
    func decodesLikeCV2(_ name: String) throws {
        let fixture = try #require(TIFFFixtures.all.first { $0.name == name })
        let dir = try TestSupport.tempDirectory("tiff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try Self.write(fixture, in: dir)

        let (image, sixteen) = try ImageFile.loadWithDepth(url)
        #expect(image.width == fixture.width && image.height == fixture.height)
        #expect(sixteen == (fixture.bits == 16))
        let planes = Plane.planes(from: image)
        #expect(Self.matches(Self.samples(planes, channels: fixture.channels, bits: fixture.bits), fixture.expected,
                             fixture: fixture))

        if let gray = fixture.gray {
            let plane = try decodeGray(url, maxEdge: 100_000, quantize8Bit: true)
            let bytes = (0..<plane.count).map { UInt8(plane.p[$0]) }
            #expect(Self.matches(bytes, gray, fixture: fixture))
        }
    }

    @Test(arguments: TIFFFixtures.all.map(\.name))
    func inHouseDecoderAgreesOnEveryVariant(_ name: String) throws {
        let fixture = try #require(TIFFFixtures.all.first { $0.name == name })
        let dir = try TestSupport.tempDirectory("tiff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try Self.write(fixture, in: dir)
        let decoded = try TIFFDecoder.decode(url)
        #expect(Self.matches(Self.samples(decoded.planes, channels: fixture.channels, bits: fixture.bits),
                             fixture.expected, fixture: fixture))
    }

    @Test func ffmpegFrameIsRoutedInHouseAndThumbnails() throws {
        let fixture = try #require(TIFFFixtures.all.first { $0.name == "ycc_yuv420p_packbits" })
        let dir = try TestSupport.tempDirectory("tiff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try Self.write(fixture, in: dir)
        #expect(try TIFFDecoder.decodeIfPreferred(url) != nil)
        let thumb = try #require(ImageFile.thumbnail(url, maxPixels: 16))
        #expect(max(thumb.width, thumb.height) == 16)
        let gray = try ImageFile.loadGray(url, maxEdge: 18)
        #expect(gray.width == 18 && gray.height == 11)
    }

    @Test func plainRGBTIFFStaysOnImageIO() throws {
        let fixture = try #require(TIFFFixtures.all.first { $0.name == "rgb8_lzw" })
        let dir = try TestSupport.tempDirectory("tiff")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try TIFFDecoder.decodeIfPreferred(try Self.write(fixture, in: dir)) == nil)
    }

    @Test func truncatedYCbCrFileThrowsInsteadOfCrashing() throws {
        let fixture = try #require(TIFFFixtures.all.first { $0.name == "ycc_yuv420p_packbits" })
        let dir = try TestSupport.tempDirectory("tiff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = try #require(Data(base64Encoded: fixture.tiff))
        let url = dir.appendingPathComponent("short.tif")
        // ffmpeg writes the IFD after the strips, so a cut file loses both the IFD and strip data.
        try bytes.prefix(bytes.count / 2).write(to: url)
        #expect(throws: (any Error).self) { try ImageFile.load(url) }
        #expect(throws: (any Error).self) { try TIFFDecoder.decode(url) }
    }

    /// An 8x8 gray PackBits TIFF whose header claims 2^28 x 2^28 tiles: the chunk buffer is sized
    /// from the tile, so it must be rejected before allocating.
    @Test func absurdTileSizeThrowsInsteadOfAllocating() throws {
        var b: [UInt8] = [0x49, 0x49, 42, 0, 8, 0, 0, 0]
        let entries: [(UInt16, UInt16, UInt32)] = [
            (256, 3, 8), (257, 3, 8), (258, 3, 8), (259, 3, 32773), (262, 3, 1), (277, 3, 1),
            (322, 4, 1 << 28), (323, 4, 1 << 28), (324, 4, 8 + 2 + 10 * 12 + 4), (325, 4, 2),
        ]
        func u16(_ v: UInt16) { b += [UInt8(v & 0xFF), UInt8(v >> 8)] }
        func u32(_ v: UInt32) { for s in stride(from: 0, to: 32, by: 8) { b.append(UInt8(v >> UInt32(s) & 0xFF)) } }
        u16(UInt16(entries.count))
        for (tag, type, value) in entries {
            u16(tag); u16(type); u32(1)
            if type == 3 { u16(UInt16(value)); u16(0) } else { u32(value) }
        }
        u32(0)
        b += [0x00, 0x7F]
        let dir = try TestSupport.tempDirectory("tiff")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tiles.tif")
        try Data(b).write(to: url)
        #expect(throws: (any Error).self) { try TIFFDecoder.decode(url) }
    }
}
