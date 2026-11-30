import Foundation
import StackAntCore
import Testing
@testable import StackAntIO

@Suite struct ExporterTests {
    @Test func rounding16to8() {
        #expect(Exporter.to8bit(0) == 0)
        #expect(Exporter.to8bit(65535) == 255)
        #expect(Exporter.to8bit(128) == 0)
        #expect(Exporter.to8bit(129) == 1)
        #expect(Exporter.to8bit(257 * 100) == 100)
        #expect(Exporter.to8bit(257 * 100 + 128) == 100)
        #expect(Exporter.to8bit(257 * 100 + 129) == 101)
        for v in 0...65535 { #expect(Int(Exporter.to8bit(UInt16(v))) == (v + 128) / 257) ; if v > 300 { break } }
    }

    @Test func jpegFrom16BitMatchesRounding() throws {
        let d = try TestSupport.scratchDir("jpeg16")
        defer { try? FileManager.default.removeItem(at: d) }
        let src = d.appendingPathComponent("s.tif")
        // flat colour so JPEG compression error stays tiny
        try TestSupport.write16BitTIFF(src, width: 32, height: 32) { _, _, c in [UInt16(257 * 40), 257 * 120 + 100, 65535][c] }
        let dst = d.appendingPathComponent("out/deep/r.jpg")
        try Exporter.exportJPEG(from: src, to: dst, quality: 100)
        let px = TestSupport.pixel(try TestSupport.readRGBA(dst), 16, 16)
        #expect(abs(px.r - 40) <= 2)
        #expect(abs(px.g - 120) <= 2)   // 257*120+100 rounds to 120 (100 < 128)
        #expect(px.b >= 253)
        #expect(!FileManager.default.fileExists(atPath: Exporter.partURL(for: dst).path))
    }

    /// focus-stack writes 8-bit TIFFs; the pipeline widens them to 16 bit (v * 257). The JPEG
    /// exported from the widened file must be the one the 8-bit original would give.
    @Test func jpegFromWidened8BitIsByteFaithful() throws {
        let d = try TestSupport.scratchDir("widen")
        defer { try? FileManager.default.removeItem(at: d) }
        let w = 256, h = 48
        func level(_ x: Int, _ y: Int, _ c: Int) -> UInt8 { UInt8(truncatingIfNeeded: (x * (c + 1) + y * 37 + c * 85) ^ (y << 2)) }
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for y in 0..<h { for x in 0..<w { for c in 0..<3 { rgb[(y * w + x) * 3 + c] = level(x, y, c) } } }
        let eight = d.appendingPathComponent("fs8.tif")
        try FrameCodec.writeTIFF(rgb: rgb, width: w, height: h, to: eight)
        let wide = d.appendingPathComponent("fs16.tif")
        try TestSupport.write16BitTIFF(wide, width: w, height: h) { x, y, c in UInt16(level(x, y, c)) * 257 }

        let decoded = try Exporter.loadRGB8(wide)
        #expect(decoded.bitsPerComponent == 8 && decoded.bitsPerPixel == 24)
        let bytes = try #require(decoded.dataProvider?.data) as Data
        #expect(decoded.bytesPerRow == w * 3 && bytes == Data(rgb), "16-bit -> 8-bit must undo v * 257 exactly")

        let fromWide = d.appendingPathComponent("a.jpg"), fromEight = d.appendingPathComponent("b.jpg")
        try Exporter.exportJPEG(from: wide, to: fromWide, quality: 95)
        try Exporter.exportJPEG(from: eight, to: fromEight, quality: 95)
        #expect(try Data(contentsOf: fromWide) == Data(contentsOf: fromEight))
    }

    @Test func tiffExportIsByteIdenticalCopy() throws {
        let d = try TestSupport.scratchDir("tiff")
        defer { try? FileManager.default.removeItem(at: d) }
        let src = d.appendingPathComponent("s.tif")
        try TestSupport.write16BitTIFF(src, width: 8, height: 8) { x, y, c in UInt16(x * 1000 + y * 10 + c) }
        let dst = d.appendingPathComponent("a/b/c.tif")
        try Exporter.exportTIFF(from: src, to: dst)
        #expect(try Data(contentsOf: src) == Data(contentsOf: dst))
        // exporting onto itself is a no-op
        try Exporter.exportTIFF(from: src, to: src)
        #expect(FileManager.default.fileExists(atPath: src.path))
    }

    @Test func failedWriteLeavesDestinationUntouched() throws {
        let d = try TestSupport.scratchDir("atomic")
        defer { try? FileManager.default.removeItem(at: d) }
        let dst = d.appendingPathComponent("keep.jpg")
        try Data("original".utf8).write(to: dst)
        // unreadable source -> exportJPEG throws before replacing
        #expect(throws: StackAntError.self) {
            try Exporter.exportJPEG(from: d.appendingPathComponent("missing.tif"), to: dst)
        }
        #expect(try String(contentsOf: dst, encoding: .utf8) == "original")
        #expect(!FileManager.default.fileExists(atPath: Exporter.partURL(for: dst).path))

        #expect(throws: StackAntError.self) {
            try Exporter.writeAtomically(to: dst) { tmp in
                try Data("partial".utf8).write(to: tmp)
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        #expect(try String(contentsOf: dst, encoding: .utf8) == "original")
        #expect(!FileManager.default.fileExists(atPath: Exporter.partURL(for: dst).path))
    }

    @Test func successReplacesExistingAtomically() throws {
        let d = try TestSupport.scratchDir("replace")
        defer { try? FileManager.default.removeItem(at: d) }
        let dst = d.appendingPathComponent("x.jpg")
        try Data("old".utf8).write(to: dst)
        try Exporter.writeAtomically(to: dst) { try Data("new".utf8).write(to: $0) }
        #expect(try String(contentsOf: dst, encoding: .utf8) == "new")
    }

    @Test func exportHonoursOptions() throws {
        let d = try TestSupport.scratchDir("opts")
        defer { try? FileManager.default.removeItem(at: d) }
        let src = d.appendingPathComponent("s.tif")
        try TestSupport.write16BitTIFF(src, width: 16, height: 16) { _, _, _ in 30000 }
        let out = d.appendingPathComponent("o")
        let both = try Exporter.export(source: src, baseName: "r", directory: out, options: ExportOptions())
        #expect(both.map(\.lastPathComponent) == ["r.tif", "r.jpg"])
        let jpgOnly = try Exporter.export(source: src, baseName: "q", directory: out, options: ExportOptions(tiff: false, jpeg: true, jpegQuality: 50))
        #expect(jpgOnly.map(\.lastPathComponent) == ["q.jpg"])
        #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("q.tif").path))
    }
}
