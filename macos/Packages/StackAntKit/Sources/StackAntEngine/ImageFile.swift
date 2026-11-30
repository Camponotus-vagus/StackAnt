import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import StackAntCore
import UniformTypeIdentifiers

/// Single-channel float image, values in 0...1.
public struct GrayImage: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public var pixels: [Float]
    public init(width: Int, height: Int, pixels: [Float]) {
        precondition(pixels.count == width * height)
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

/// Image decoding, encoding and thumbnails on top of ImageIO.
///
/// Decoding reads the raw samples of the decoded CGImage instead of drawing it, so
/// no colour management is applied: a 16-bit TIFF round-trips bit-exactly, which is
/// what cv2.imread did in the Python app.
public enum ImageFile {
    /// 8/16-bit (or float) TIFF/PNG/JPEG as interleaved Float32 RGB in 0...1.
    public static func load(_ url: URL) throws -> RGBImage {
        try loadWithDepth(url).image
    }

    /// Same as `load`, also reporting whether the file stores more than 8 bits per sample.
    public static func loadWithDepth(_ url: URL) throws -> (image: RGBImage, sixteenBit: Bool) {
        let decoded = try decodePlanes(url)
        return (Plane.interleave(decoded.planes), decoded.sixteenBit)
    }

    /// Grayscale, long edge reduced to `maxEdge` by area averaging (no change when already smaller).
    public static func loadGray(_ url: URL, maxEdge: Int) throws -> GrayImage {
        let plane = try decodeGray(url, maxEdge: maxEdge, quantize8Bit: false)
        var inv255 = Float(1.0 / 255.0)
        vDSP_vsmul(plane.p, 1, &inv255, plane.p, 1, vDSP_Length(plane.count))
        return GrayImage(width: plane.width, height: plane.height,
                         pixels: Array(UnsafeBufferPointer(start: plane.p, count: plane.count)))
    }

    /// Writes uncompressed 16-bit RGB TIFF (atomically).
    public static func save16BitTIFF(_ image: RGBImage, to url: URL) throws {
        try writeTIFF(planes: Plane.planes(from: image), bits: 16, to: url)
    }

    /// Writes uncompressed 8-bit RGB TIFF (atomically).
    public static func save8BitTIFF(_ image: RGBImage, to url: URL) throws {
        try writeTIFF(planes: Plane.planes(from: image), bits: 8, to: url)
    }

    /// Thumbnail whose longest edge is at most `maxPixels`, with EXIF orientation applied.
    public static func thumbnail(_ url: URL, maxPixels: Int) -> CGImage? {
        if let decoded = try? TIFFDecoder.decodeIfPreferred(url) {
            return cgImage(from: Plane.interleave(decoded.planes), maxPixels: max(maxPixels, 1))
        }
        if let thumb = imageIOThumbnail(url, maxPixels: maxPixels) { return thumb }
        guard let decoded = try? TIFFDecoder.decode(url) else { return nil }
        return cgImage(from: Plane.interleave(decoded.planes), maxPixels: max(maxPixels, 1))
    }

    private static func imageIOThumbnail(_ url: URL, maxPixels: Int) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else { return nil }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixels, 1),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary)
    }

    /// 8-bit sRGB CGImage for display. `maxPixels` limits the longest edge (area averaging); 0 keeps full size.
    public static func cgImage(from image: RGBImage, maxPixels: Int) -> CGImage {
        var planes = Plane.planes(from: image)
        let longest = max(image.width, image.height)
        if maxPixels > 0 && longest > maxPixels {
            let scale = Double(maxPixels) / Double(longest)
            let dw = max(1, Int((Double(image.width) * scale).rounded()))
            let dh = max(1, Int((Double(image.height) * scale).rounded()))
            planes = planes.map { resizeArea($0, width: dw, height: dh) }
        }
        let w = planes[0].width, h = planes[0].height
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        let rp = planes[0].p, gp = planes[1].p, bp = planes[2].p
        for i in 0..<(w * h) {
            bytes[4 * i] = quantize8(rp[i])
            bytes[4 * i + 1] = quantize8(gp[i])
            bytes[4 * i + 2] = quantize8(bp[i])
        }
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                               space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true,
                               intent: .defaultIntent)
        else {
            // Allocating a 4-channel bitmap of valid size cannot fail; keep a visible fallback anyway.
            return Self.fallbackImage()
        }
        return cg
    }

    private static func fallbackImage() -> CGImage {
        let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return ctx.makeImage()!
    }
}

@inline(__always)
func quantize8(_ v: Float) -> UInt8 {
    let x = v * 255 + 0.5
    if !(x > 0) { return 0 }  // also catches NaN
    return x >= 255 ? 255 : UInt8(x)
}

// MARK: - Decoding

struct DecodedPlanes {
    var planes: [Plane]
    var sixteenBit: Bool
}

func decodePlanes(_ url: URL) throws -> DecodedPlanes {
    if let decoded = try TIFFDecoder.decodeIfPreferred(url) { return decoded }
    do {
        return try decodePlanes(try decodeCGImage(url), url: url)
    } catch {
        guard let decoded = try? TIFFDecoder.decode(url) else { throw error }
        return decoded
    }
}

private func decodePlanes(_ cg: CGImage, url: URL) throws -> DecodedPlanes {
    if let raw = readRawSamples(cg) { return raw }
    // Palette, CMYK, Lab and other exotic layouts: let CoreGraphics convert to sRGB 8-bit.
    return try renderFallback(cg, url: url)
}

private func decodeCGImage(_ url: URL) throws -> CGImage {
    let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
          CGImageSourceGetCount(source) > 0
    else { throw StackAntError.unreadableInput(url.path) }
    let imageOptions: [CFString: Any] = [kCGImageSourceShouldAllowFloat: true]
    guard let cg = CGImageSourceCreateImageAtIndex(source, 0, imageOptions as CFDictionary),
          CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { throw StackAntError.unreadableInput(url.path) }
    return cg
}

/// Where R, G and B live inside the raw sample buffer of a decoded CGImage.
private struct RawLayout {
    let data: CFData
    let base: UnsafePointer<UInt8>
    let width: Int
    let height: Int
    let bytesPerRow: Int
    let components: Int
    let bitsPerComponent: Int
    /// Memory index of R, G, B within one pixel (all equal for grayscale).
    let memIndex: [Int]
    let kind: SampleKind
}

private func rawLayout(_ cg: CGImage) -> RawLayout? {
    let bpc = cg.bitsPerComponent, bpp = cg.bitsPerPixel
    guard bpc > 0, bpp % bpc == 0, let space = cg.colorSpace else { return nil }
    let comps = bpp / bpc
    let info = cg.bitmapInfo
    let alpha = cg.alphaInfo
    let alphaFirst = [CGImageAlphaInfo.first, .premultipliedFirst, .noneSkipFirst].contains(alpha)
    let hasAlphaSlot = alpha != .none

    // Logical component indices of R, G, B within one pixel.
    let rgbIndex: [Int]
    switch (space.model, comps) {
    case (.monochrome, 1), (.monochrome, 2):
        rgbIndex = alphaFirst && comps == 2 ? [1, 1, 1] : [0, 0, 0]
    case (.rgb, 3) where !hasAlphaSlot:
        rgbIndex = [0, 1, 2]
    case (.rgb, 4) where hasAlphaSlot:
        rgbIndex = alphaFirst ? [1, 2, 3] : [0, 1, 2]
    default:
        return nil
    }

    let isFloat = info.contains(.floatComponents)
    let order = info.intersection(.byteOrderMask)
    let littleEndian = order == .byteOrder16Little || order == .byteOrder32Little
    // 8-bit pixels stored in a little-endian 32-bit word keep component order reversed in memory.
    let reversed8 = bpc == 8 && comps == 4 && order == .byteOrder32Little

    let kind: SampleKind
    switch (bpc, isFloat) {
    case (8, false): kind = .u8
    case (16, false): kind = .u16(little: littleEndian)
    case (16, true): kind = .f16(little: littleEndian)
    case (32, true): kind = .f32(little: littleEndian)
    default: return nil
    }

    guard let data = cg.dataProvider?.data, let base = CFDataGetBytePtr(data) else { return nil }
    let w = cg.width, h = cg.height, bpr = cg.bytesPerRow
    guard CFDataGetLength(data) >= (h - 1) * bpr + w * bpp / 8 else { return nil }
    return RawLayout(
        data: data, base: base, width: w, height: h, bytesPerRow: bpr, components: comps, bitsPerComponent: bpc,
        memIndex: rgbIndex.map { reversed8 ? comps - 1 - $0 : $0 }, kind: kind)
}

private func readRawSamples(_ cg: CGImage) -> DecodedPlanes? {
    guard let layout = rawLayout(cg) else { return nil }
    let w = layout.width, h = layout.height
    let memIndex = layout.memIndex
    let planes = (0..<3).map { _ in Plane(width: w, height: h, zero: false) }
    let bytesPerSample = layout.bitsPerComponent / 8
    withExtendedLifetime(layout.data) {
        for y in 0..<h {
            let rowPtr = UnsafeRawPointer(layout.base + y * layout.bytesPerRow)
            let distinct = memIndex[0] != memIndex[1]
            for c in 0..<(distinct ? 3 : 1) {
                let out = planes[c].p + y * w
                let offset = memIndex[c] * bytesPerSample
                readRow(rowPtr + offset, stride: layout.components * bytesPerSample, count: w, kind: layout.kind, into: out)
            }
            if !distinct {
                planes[1].p.advanced(by: y * w).update(from: planes[0].p + y * w, count: w)
                planes[2].p.advanced(by: y * w).update(from: planes[0].p + y * w, count: w)
            }
        }
    }
    return DecodedPlanes(planes: planes, sixteenBit: layout.bitsPerComponent > 8)
}

/// cv2-style fixed-point luma straight from 8-bit samples (0...255 scale). Scoring only needs
/// grayscale, and going through three full-size Float planes cost ~100 MB per 4K frame per worker.
/// nil for anything that is not plain 8-bit integer data.
private func readGray8(_ cg: CGImage) -> Plane? {
    guard let layout = rawLayout(cg), case .u8 = layout.kind else { return nil }
    let w = layout.width, h = layout.height
    let gray = Plane(width: w, height: h, zero: false)
    let stride = layout.components
    let ri = layout.memIndex[0], gi = layout.memIndex[1], bi = layout.memIndex[2]
    withExtendedLifetime(layout.data) {
        for y in 0..<h {
            let row = layout.base + y * layout.bytesPerRow
            let out = gray.p + y * w
            if ri == gi {
                for x in 0..<w { out[x] = Float(row[x * stride + ri]) }
            } else {
                for x in 0..<w {
                    let px = row + x * stride
                    let r = Int32(px[ri]), g = Int32(px[gi]), b = Int32(px[bi])
                    out[x] = Float((4899 * r + 9617 * g + 1868 * b + 8192) >> 14)
                }
            }
        }
    }
    return gray
}

private enum SampleKind {
    case u8
    case u16(little: Bool)
    case f16(little: Bool)
    case f32(little: Bool)
}

private func readRow(_ src: UnsafeRawPointer, stride: Int, count: Int, kind: SampleKind,
                     into out: UnsafeMutablePointer<Float>) {
    switch kind {
    case .u8:
        let k: Float = 1.0 / 255.0
        for x in 0..<count { out[x] = Float(src.load(fromByteOffset: x * stride, as: UInt8.self)) * k }
    case .u16(let little):
        let k: Float = 1.0 / 65535.0
        for x in 0..<count {
            let raw = src.loadUnaligned(fromByteOffset: x * stride, as: UInt16.self)
            let v = little ? UInt16(littleEndian: raw) : UInt16(bigEndian: raw)
            out[x] = Float(v) * k
        }
    case .f16(let little):
        for x in 0..<count {
            let raw = src.loadUnaligned(fromByteOffset: x * stride, as: UInt16.self)
            let bits = little ? UInt16(littleEndian: raw) : UInt16(bigEndian: raw)
            out[x] = Float(Float16(bitPattern: bits))
        }
    case .f32(let little):
        for x in 0..<count {
            let raw = src.loadUnaligned(fromByteOffset: x * stride, as: UInt32.self)
            let v = little ? UInt32(littleEndian: raw) : UInt32(bigEndian: raw)
            out[x] = Float(bitPattern: v)
        }
    }
}

private func renderFallback(_ cg: CGImage, url: URL) throws -> DecodedPlanes {
    let w = cg.width, h = cg.height
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw StackAntError.unreadableInput(url.path) }
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    guard let raw = ctx.data else { throw StackAntError.unreadableInput(url.path) }
    let base = raw.assumingMemoryBound(to: UInt8.self)
    let bpr = ctx.bytesPerRow
    let planes = (0..<3).map { _ in Plane(width: w, height: h, zero: false) }
    for y in 0..<h {
        let row = base + y * bpr
        for c in 0..<3 {
            let out = planes[c].p + y * w
            for x in 0..<w { out[x] = Float(row[4 * x + c]) * (1.0 / 255.0) }
        }
    }
    return DecodedPlanes(planes: planes, sixteenBit: false)
}

/// Grayscale as cv2.imread(..., IMREAD_GRAYSCALE) followed by the Python `_read_gray`:
/// fixed-point Y on 8-bit samples, then INTER_AREA to (int(w*s), int(h*s)).
/// Values are on the 0...255 scale. With `quantize8Bit` they sit on the integer grid
/// exactly as cv2 would produce them; without it they keep full precision.
func decodeGray(_ url: URL, maxEdge: Int, quantize8Bit: Bool) throws -> Plane {
    let decoded: DecodedPlanes
    if let inHouse = try TIFFDecoder.decodeIfPreferred(url) {
        decoded = inHouse
    } else if let cg = try? decodeCGImage(url) {
        if quantize8Bit, let gray = readGray8(cg) { return resizeGray(gray, maxEdge: maxEdge, quantize8Bit: true) }
        decoded = try decodePlanes(cg, url: url)
    } else {
        decoded = try TIFFDecoder.decode(url)
    }
    return grayPlane(from: decoded.planes, maxEdge: maxEdge, quantize8Bit: quantize8Bit)
}

func grayPlane(from planes: [Plane], maxEdge: Int, quantize8Bit: Bool) -> Plane {
    let w = planes[0].width, h = planes[0].height
    let n = w * h
    let gray = Plane(width: w, height: h, zero: false)
    if quantize8Bit {
        let rp = planes[0].p, gp = planes[1].p, bp = planes[2].p, o = gray.p
        for i in 0..<n {
            let r = Int32((rp[i] * 255).rounded())
            let g = Int32((gp[i] * 255).rounded())
            let b = Int32((bp[i] * 255).rounded())
            o[i] = Float((4899 * r + 9617 * g + 1868 * b + 8192) >> 14)
        }
    } else {
        let tmp = grayPlane(r: planes[0], g: planes[1], b: planes[2])
        gray.p.update(from: tmp.p, count: n)
        var scale255 = Float(255)
        vDSP_vsmul(gray.p, 1, &scale255, gray.p, 1, vDSP_Length(n))
    }
    return resizeGray(gray, maxEdge: maxEdge, quantize8Bit: quantize8Bit)
}

/// Area-downscales a 0...255 grayscale plane like the Python `_read_gray`.
private func resizeGray(_ gray: Plane, maxEdge: Int, quantize8Bit: Bool) -> Plane {
    let w = gray.width, h = gray.height
    var result = gray
    let longest = max(w, h)
    if maxEdge > 0 && longest > maxEdge {
        let s = Double(maxEdge) / Double(longest)
        let dw = max(1, Int(Double(w) * s))
        let dh = max(1, Int(Double(h) * s))
        result = resizeArea(gray, width: dw, height: dh)
        if quantize8Bit {
            let p = result.p
            for i in 0..<result.count { p[i] = min(max(p[i].rounded(.toNearestOrEven), 0), 255) }
        }
    }
    return result
}
