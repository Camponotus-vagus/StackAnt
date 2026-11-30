import CoreGraphics
import Foundation
import ImageIO
import StackAntCore
import UniformTypeIdentifiers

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

enum FrameCodec {
    /// Converts BGRA rows (with row padding) to tightly packed RGB, applying `orientation`.
    static func packRGB(
        bgra: [UInt8], width w: Int, height h: Int, bytesPerRow: Int, orientation o: Orientation
    ) -> (rgb: [UInt8], width: Int, height: Int) {
        let (ow, oh) = o.outputSize(width: w, height: h)
        let rgb = [UInt8](unsafeUninitializedCapacity: ow * oh * 3) { out, count in
            count = ow * oh * 3
            bgra.withUnsafeBufferPointer { src in
                if o.isIdentity {
                    for y in 0..<h {
                        var s = y * bytesPerRow
                        var d = y * w * 3
                        for _ in 0..<w {
                            out[d] = src[s + 2]; out[d + 1] = src[s + 1]; out[d + 2] = src[s]
                            s += 4; d += 3
                        }
                    }
                    return
                }
                // Offsets so the transformed pixel-index corners land on 0.
                let xs = [0, (w - 1) * o.a, (h - 1) * o.c, (w - 1) * o.a + (h - 1) * o.c]
                let ys = [0, (w - 1) * o.b, (h - 1) * o.d, (w - 1) * o.b + (h - 1) * o.d]
                let tx = -xs.min()!, ty = -ys.min()!
                for y in 0..<h {
                    for x in 0..<w {
                        let s = y * bytesPerRow + x * 4
                        let dx = o.a * x + o.c * y + tx
                        let dy = o.b * x + o.d * y + ty
                        let d = (dy * ow + dx) * 3
                        out[d] = src[s + 2]; out[d + 1] = src[s + 1]; out[d + 2] = src[s]
                    }
                }
            }
        }
        return (rgb, ow, oh)
    }

    /// Lossless, uncompressed 8-bit RGB TIFF.
    static func writeTIFF(rgb: [UInt8], width: Int, height: Int, to url: URL) throws {
        let data = Data(rgb)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let image = try Exporter.makeRGB8Image(data: data, width: width, height: height, space: space)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
            throw StackAntError.extractionFailed("Cannot create TIFF at \(url.path)")
        }
        CGImageDestinationAddImage(dest, image, [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1],
        ] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw StackAntError.extractionFailed("Cannot write \(url.lastPathComponent) (disk full?)")
        }
    }
}
