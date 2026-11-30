import Foundation
import Testing
@testable import StackAntIO

/// ffmpeg's TIFF frames (YCbCr 4:2:0, PackBits) are what the Python app leaves in a folder;
/// ImageIO opens them but reports no pixel size.
@Suite struct FolderImageSizeTests {
    /// Minimal 8-bit YCbCr 4:2:0 PackBits TIFF laid out like ffmpeg's: pixel data first, IFD last.
    static func ycbcrTIFF(width: Int, height: Int, littleEndian: Bool) -> Data {
        var out: [UInt8] = []
        func u16(_ v: Int) { out += littleEndian ? [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] : [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
        func u32(_ v: Int) {
            if littleEndian { u16(v & 0xFFFF); u16(v >> 16) } else { u16(v >> 16); u16(v & 0xFFFF) }
        }
        out += littleEndian ? [0x49, 0x49] : [0x4D, 0x4D]
        u16(42)
        // Each 2x2 block is 4 Y + Cb + Cr = 6 bytes; one PackBits literal run per block row.
        let blocksPerRow = width / 2
        var pixels: [UInt8] = []
        for _ in 0..<(height / 2) {
            var row: [UInt8] = []
            for b in 0..<blocksPerRow { row += [UInt8(60 + b % 100), 70, 80, 90, 128, 128] }
            var i = 0
            while i < row.count {
                let n = min(128, row.count - i)
                pixels.append(UInt8(n - 1))
                pixels += row[i..<(i + n)]
                i += n
            }
        }
        let dataOffset = 8
        let ifdOffset = dataOffset + pixels.count + (pixels.count % 2)
        u32(ifdOffset)
        out += pixels
        if pixels.count % 2 == 1 { out.append(0) }
        let entries: [(tag: Int, type: Int, count: Int, value: Int)] = [
            (256, 3, 1, width), (257, 3, 1, height), (258, 3, 1, 8), (259, 3, 1, 32773),
            (262, 3, 1, 6), (273, 4, 1, dataOffset), (277, 3, 1, 3), (278, 3, 1, height),
            (279, 4, 1, pixels.count), (530, 3, 2, 0x0002_0002),
        ]
        u16(entries.count)
        for e in entries {
            u16(e.tag); u16(e.type); u32(e.count)
            if e.tag == 530 {
                u16(2); u16(2)
            } else if e.type == 3 {
                u16(e.value); u16(0)
            } else {
                u32(e.value)
            }
        }
        u32(0)
        return Data(out)
    }

    @Test(arguments: [true, false])
    func ycbcrTIFFHasASize(littleEndian: Bool) throws {
        let d = try TestSupport.scratchDir("ycbcrsize")
        defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("frame_00000.tif")
        try Self.ycbcrTIFF(width: 640, height: 360, littleEndian: littleEndian).write(to: url)
        let size = try #require(FolderLoader.imageSize(of: url))
        #expect(size.width == 640 && size.height == 360)
    }

    @Test func notATIFFHasNoSize() throws {
        let d = try TestSupport.scratchDir("nosize")
        defer { try? FileManager.default.removeItem(at: d) }
        let url = d.appendingPathComponent("frame.tif")
        try Data("not an image at all".utf8).write(to: url)
        #expect(FolderLoader.imageSize(of: url) == nil)
        #expect(FolderLoader.imageSize(of: d.appendingPathComponent("missing.tif")) == nil)
    }
}
