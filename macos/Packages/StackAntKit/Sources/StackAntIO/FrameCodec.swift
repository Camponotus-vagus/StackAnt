import CoreGraphics
import Foundation
import StackAntCore
import zlib

/// Integer 2x2 orientation matrix derived from a video track's preferredTransform
/// (rotations by multiples of 90 degrees and flips; anything else is treated as identity).
struct Orientation: Sendable, Equatable {
    // x' = a*x + c*y + tx ; y' = b*x + d*y + ty  (y axis pointing down, like pixel rows)
    var a = 1, b = 0, c = 0, d = 1

    var isIdentity: Bool { self == Orientation() }

    init() {}

    init(_ t: CGAffineTransform) {
        let vals = [t.a, t.b, t.c, t.d]
        let rounded = vals.map { $0.rounded() }
        guard zip(vals, rounded).allSatisfy({ abs($0 - $1) < 0.01 }) else { return }
        a = Int(rounded[0]); b = Int(rounded[1]); c = Int(rounded[2]); d = Int(rounded[3])
        if abs(a * d - b * c) != 1 { self = Orientation() }
    }

    func outputSize(width w: Int, height h: Int) -> (width: Int, height: Int) {
        (abs(a) * (w - 1) + abs(c) * (h - 1) + 1, abs(b) * (w - 1) + abs(d) * (h - 1) + 1)
    }
}

/// How a video's Y'CbCr samples map to RGB. Coefficients are FFmpeg's 16.16 `ff_yuv2rgb_coeffs`
/// rows, so the conversion reproduces what `ffmpeg -pix_fmt rgb24` (and so the Python app) produces.
struct YCbCrMatrix: Sendable, Equatable {
    enum Standard: String, Sendable { case bt601, bt709, bt2020, smpte240M }

    let standard: Standard
    let fullRange: Bool

    /// crv, cbu, cgu, cgv for limited-range chroma.
    private var table: (Int, Int, Int, Int) {
        switch standard {
        case .bt601: (104_597, 132_201, 25_675, 53_279)
        case .bt709: (117_489, 138_438, 13_975, 34_925)
        case .bt2020: (110_013, 140_363, 12_277, 42_626)
        case .smpte240M: (117_579, 136_230, 16_907, 35_559)
        }
    }

    /// FFmpeg's fixed-point constants for its arm64 NEON yuv420p -> rgb24 kernel: values are in
    /// half output levels, every product truncates, and the final shift rounds.
    var fixedPoint: YCbCrFixedPoint {
        var (crv, cbu, cgu, cgv) = table
        let cy: Int
        let yOffset: Int
        if fullRange {
            cy = 1 << 16
            yOffset = 0
            crv = crv * 224 / 255; cbu = cbu * 224 / 255; cgu = cgu * 224 / 255; cgv = cgv * 224 / 255
        } else {
            cy = (1 << 16) * 255 / 219
            yOffset = 16 << 3
        }
        func q13(_ v: Int) -> Int32 { Int32((v * (1 << 13) + (1 << 15)) >> 16) }
        return YCbCrFixedPoint(
            yCoeff: q13(cy), yOffset: Int32(yOffset),
            v2r: q13(crv), u2g: q13(-cgu), v2g: q13(-cgv), u2b: q13(cbu))
    }
}

struct YCbCrFixedPoint: Sendable, Equatable {
    let yCoeff: Int32, yOffset: Int32, v2r: Int32, u2g: Int32, v2g: Int32, u2b: Int32
}

enum FrameCodec {
    /// Packed RGB from 8-bit 4:2:0 bi-planar Y'CbCr (nearest-neighbour chroma, as FFmpeg does).
    static func rgb(
        luma: UnsafeRawBufferPointer, lumaBytesPerRow: Int,
        chroma: UnsafeRawBufferPointer, chromaBytesPerRow: Int,
        width w: Int, height h: Int, matrix: YCbCrMatrix
    ) -> [UInt8] {
        let k = matrix.fixedPoint
        @inline(__always) func mulh(_ a: Int32, _ b: Int32) -> Int32 { (2 &* a &* b) >> 16 }
        @inline(__always) func narrow(_ v: Int32) -> UInt8 { UInt8(clamping: (v &+ 1) >> 1) }
        return [UInt8](unsafeUninitializedCapacity: w * h * 3) { out, count in
            count = w * h * 3
            guard let yBase = luma.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  let cBase = chroma.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  let dst = out.baseAddress
            else { return }
            for y in 0..<h {
                let yRow = yBase + y * lumaBytesPerRow
                let cRow = cBase + (y >> 1) * chromaBytesPerRow
                var d = dst + y * w * 3
                var x = 0
                while x < w {
                    let u = Int32(cRow[x & ~1]) << 3 - 1024
                    let v = Int32(cRow[(x & ~1) + 1]) << 3 - 1024
                    let r = mulh(v, k.v2r)
                    let g = mulh(u, k.u2g) &+ mulh(v, k.v2g)
                    let b = mulh(u, k.u2b)
                    let end = min(x + 2, w)
                    while x < end {
                        let l = mulh(Int32(yRow[x]) << 3 - k.yOffset, k.yCoeff)
                        d[0] = narrow(l &+ r); d[1] = narrow(l &+ g); d[2] = narrow(l &+ b)
                        d += 3
                        x += 1
                    }
                }
            }
        }
    }

    /// Converts rows of `bytesPerPixel`-sized pixels (with row padding) to tightly packed RGB,
    /// applying `orientation`. `rgbOffsets` locate R, G and B inside a pixel.
    static func packRGB(
        _ pixels: [UInt8], width w: Int, height h: Int, bytesPerRow: Int,
        bytesPerPixel bpp: Int, rgbOffsets: (Int, Int, Int), orientation o: Orientation
    ) -> (rgb: [UInt8], width: Int, height: Int) {
        let (ow, oh) = o.outputSize(width: w, height: h)
        let (ro, go, bo) = rgbOffsets
        let rgb = [UInt8](unsafeUninitializedCapacity: ow * oh * 3) { out, count in
            count = ow * oh * 3
            pixels.withUnsafeBufferPointer { src in
                if o.isIdentity {
                    for y in 0..<h {
                        var s = y * bytesPerRow
                        var d = y * w * 3
                        for _ in 0..<w {
                            out[d] = src[s + ro]; out[d + 1] = src[s + go]; out[d + 2] = src[s + bo]
                            s += bpp; d += 3
                        }
                    }
                    return
                }
                // Offsets so the transformed pixel-index corners land on 0.
                let xs = [0, (w - 1) * o.a, (h - 1) * o.c, (w - 1) * o.a + (h - 1) * o.c]
                let ys = [0, (w - 1) * o.b, (h - 1) * o.d, (w - 1) * o.b + (h - 1) * o.d]
                let tx = -(xs.min() ?? 0), ty = -(ys.min() ?? 0)
                for y in 0..<h {
                    for x in 0..<w {
                        let s = y * bytesPerRow + x * bpp
                        let dx = o.a * x + o.c * y + tx
                        let dy = o.b * x + o.d * y + ty
                        let d = (dy * ow + dx) * 3
                        out[d] = src[s + ro]; out[d + 1] = src[s + go]; out[d + 2] = src[s + bo]
                    }
                }
            }
        }
        return (rgb, ow, oh)
    }

    static func packRGB(
        bgra: [UInt8], width w: Int, height h: Int, bytesPerRow: Int, orientation o: Orientation
    ) -> (rgb: [UInt8], width: Int, height: Int) {
        packRGB(bgra, width: w, height: h, bytesPerRow: bytesPerRow, bytesPerPixel: 4, rgbOffsets: (2, 1, 0), orientation: o)
    }

    /// Lossless 8-bit RGB TIFF, Deflate-compressed (zlib level 1, horizontal predictor, 64-row
    /// strips), with an sRGB profile. Video frames shrink about 5x; ImageIO's own encoders are either much slower
    /// (LZW, 37 ms per 1080p frame) or barely compress (PackBits), and every TIFF reader
    /// (ImageIO, libtiff in focus-stack) handles Deflate.
    static func writeTIFF(rgb: [UInt8], width: Int, height: Int, to url: URL) throws {
        let data = try rgb.withUnsafeBytes { try deflateTIFF(rgb: $0, width: width, height: height) }
        do { try data.write(to: url) } catch {
            throw StackAntError.extractionFailed("Cannot write \(url.lastPathComponent) (disk full?)")
        }
    }

    static let rowsPerStrip = 64

    static func deflateTIFF(rgb: UnsafeRawBufferPointer, width w: Int, height h: Int) throws -> Data {
        guard w > 0, h > 0, rgb.count >= w * h * 3, let src = rgb.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            throw StackAntError.extractionFailed("empty frame")
        }
        let rps = min(rowsPerStrip, h)
        let strips = (h + rps - 1) / rps
        let icc = sRGBProfile
        var out = Data(capacity: w * h * 3 / 3 + 4096)
        out.append(contentsOf: [0x49, 0x49, 42, 0, 0, 0, 0, 0])
        var offsets: [Int] = [], counts: [Int] = []
        let rowBytes = w * 3
        var buffer = [UInt8](repeating: 0, count: Int(compressBound(uLong(rowBytes * rps))))
        var residuals = [UInt8](repeating: 0, count: rowBytes * rps)
        for s in 0..<strips {
            let rows = min(rps, h - s * rps)
            let length = rows * rowBytes
            residuals.withUnsafeMutableBufferPointer { dst in
                guard let d = dst.baseAddress else { return }
                for r in 0..<rows {
                    let row = src + (s * rps + r) * rowBytes
                    let out = d + r * rowBytes
                    out[0] = row[0]; out[1] = row[1]; out[2] = row[2]
                    for i in stride(from: 3, to: rowBytes, by: 1) { out[i] = row[i] &- row[i - 3] }
                }
            }
            var written = uLongf(buffer.count)
            let status = compress2(&buffer, &written, residuals, uLong(length), 1)
            guard status == Z_OK else { throw StackAntError.extractionFailed("Deflate failed (\(status))") }
            offsets.append(out.count)
            counts.append(Int(written))
            out.append(buffer, count: Int(written))
        }

        func pad() { if out.count % 2 == 1 { out.append(0) } }
        func u16(_ v: Int) { out.append(UInt8(v & 0xFF)); out.append(UInt8(v >> 8 & 0xFF)) }
        func u32(_ v: Int) { for shift in stride(from: 0, to: 32, by: 8) { out.append(UInt8(v >> shift & 0xFF)) } }
        pad()
        let bitsAt = out.count
        u16(8); u16(8); u16(8)
        let iccAt = out.count
        out.append(icc)
        pad()
        let offsetsAt = out.count
        offsets.forEach(u32)
        let countsAt = out.count
        counts.forEach(u32)
        pad()
        guard out.count <= Int(UInt32.max) else { throw StackAntError.extractionFailed("frame too large for TIFF") }

        enum Kind: Int { case short = 3, long = 4, undefined = 7 }
        var entries: [(tag: Int, kind: Kind, count: Int, value: Int)] = [
            (256, .long, 1, w), (257, .long, 1, h), (258, .short, 3, bitsAt), (259, .short, 1, 8),
            (262, .short, 1, 2), (273, .long, strips, strips == 1 ? offsets[0] : offsetsAt),
            (277, .short, 1, 3), (278, .long, 1, rps),
            (279, .long, strips, strips == 1 ? counts[0] : countsAt), (284, .short, 1, 1), (317, .short, 1, 2),
        ]
        if !icc.isEmpty { entries.append((34675, .undefined, icc.count, iccAt)) }
        let ifd = out.count
        u16(entries.count)
        for e in entries {
            u16(e.tag); u16(e.kind.rawValue); u32(e.count)
            if e.kind == .short && e.count == 1 { u16(e.value); u16(0) } else { u32(e.value) }
        }
        u32(0)
        out.replaceSubrange(4..<8, with: [UInt8(ifd & 0xFF), UInt8(ifd >> 8 & 0xFF), UInt8(ifd >> 16 & 0xFF), UInt8(ifd >> 24 & 0xFF)])
        return out
    }

    private static let sRGBProfile: Data = CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData() as Data? ?? Data()
}
