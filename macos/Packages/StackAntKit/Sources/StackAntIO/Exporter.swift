import CoreGraphics
import Foundation
import ImageIO
import StackAntCore
import UniformTypeIdentifiers

/// TIFF/JPEG export (port of exporter.py). All writes go through `<stem>.part.<ext>` and an
/// atomic rename, so a failure never leaves a truncated destination.
public enum Exporter {
    public static func partURL(for dst: URL) -> URL {
        dst.deletingLastPathComponent()
            .appendingPathComponent("\(dst.deletingPathExtension().lastPathComponent).part.\(dst.pathExtension)")
    }

    /// Runs `write(tmp)` then renames into place; `dst` is untouched if anything fails.
    public static func writeAtomically(to dst: URL, _ write: (URL) throws -> Void) throws {
        try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = partURL(for: dst)
        try? FileManager.default.removeItem(at: tmp)
        do {
            try write(tmp)
            guard rename(tmp.path, dst.path) == 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            if error is StackAntError { throw error }
            throw StackAntError.exportFailed("Could not write \(dst.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Lossless copy of the source TIFF (clonefile on APFS).
    public static func exportTIFF(from src: URL, to dst: URL) throws {
        if src.resolvingSymlinksInPath().standardizedFileURL == dst.resolvingSymlinksInPath().standardizedFileURL { return }
        try writeAtomically(to: dst) { tmp in try FileManager.default.copyItem(at: src, to: tmp) }
    }

    public static func exportJPEG(from src: URL, to dst: URL, quality: Int = 95) throws {
        try writeAtomically(to: dst) { tmp in
            let image = try loadRGB8(src)
            guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw StackAntError.exportFailed("Cannot create JPEG destination")
            }
            let q = Double(min(100, max(1, quality))) / 100
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw StackAntError.exportFailed("JPEG encoding failed") }
        }
    }

    /// Writes `<baseName>.tif` / `<baseName>.jpg` into `directory`; returns the files written.
    public static func export(source: URL, baseName: String, directory: URL, options: ExportOptions) throws -> [URL] {
        var written: [URL] = []
        if options.tiff {
            let dst = directory.appendingPathComponent("\(baseName).tif")
            try exportTIFF(from: source, to: dst)
            written.append(dst)
        }
        if options.jpeg {
            let dst = directory.appendingPathComponent("\(baseName).jpg")
            try exportJPEG(from: source, to: dst, quality: options.jpegQuality)
            written.append(dst)
        }
        return written
    }

    // MARK: pixel conversion

    /// 16-bit to 8-bit with rounding to nearest: (v + 128) / 257 (65535 maps to 255).
    @inline(__always)
    public static func to8bit(_ v: UInt16) -> UInt8 { UInt8((UInt32(v) + 128) / 257) }

    public static func loadImage(_ url: URL) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw StackAntError.exportFailed("Cannot read image \(url.lastPathComponent)") }
        return image
    }

    /// 8-bit RGB version of the file's first image. 16-bit data is converted by hand so the
    /// rounding is exact and matches the Python app.
    static func loadRGB8(_ url: URL) throws -> CGImage {
        let image = try loadImage(url)
        let rgb = image.colorSpace?.model == .rgb
        if image.bitsPerComponent == 8, rgb, [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) { return image }
        let space = rgb ? image.colorSpace! : CGColorSpace(name: CGColorSpace.sRGB)!
        if image.bitsPerComponent > 8 { return try convert16(image, space: space) }
        return try renderRGB8(image, space: space)
    }

    private static func renderRGB8(_ image: CGImage, space: CGColorSpace) throws -> CGImage {
        guard let ctx = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { throw StackAntError.exportFailed("Cannot allocate 8-bit context") }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let out = ctx.makeImage() else { throw StackAntError.exportFailed("Cannot render image") }
        return out
    }

    private static func convert16(_ image: CGImage, space: CGColorSpace) throws -> CGImage {
        let w = image.width, h = image.height
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 16, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        ), let base = ctx.data else { throw StackAntError.exportFailed("Cannot allocate 16-bit context") }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bpr = ctx.bytesPerRow
        var out = Data(count: w * h * 3)
        out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            for y in 0..<h {
                let row = (base + y * bpr).assumingMemoryBound(to: UInt16.self)
                let d = dst.baseAddress!.assumingMemoryBound(to: UInt8.self) + y * w * 3
                for x in 0..<w {
                    d[x * 3] = to8bit(row[x * 4])
                    d[x * 3 + 1] = to8bit(row[x * 4 + 1])
                    d[x * 3 + 2] = to8bit(row[x * 4 + 2])
                }
            }
        }
        return try makeRGB8Image(data: out, width: w, height: h, space: space)
    }

    /// CGImage over tightly packed 8-bit RGB (24 bpp, no alpha).
    static func makeRGB8Image(data: Data, width: Int, height: Int, space: CGColorSpace) throws -> CGImage {
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw StackAntError.exportFailed("Cannot build RGB image") }
        return image
    }
}
