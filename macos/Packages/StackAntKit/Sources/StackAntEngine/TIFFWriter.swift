import CoreGraphics
import Foundation
import ImageIO
import StackAntCore
import UniformTypeIdentifiers

/// Writes planar Float RGB (0...1) as an uncompressed RGB TIFF, via a temporary file
/// in the same directory that replaces the destination only when complete.
func writeTIFF(planes: [Plane], bits: Int, to url: URL) throws {
    precondition(planes.count == 3 && (bits == 8 || bits == 16))
    let w = planes[0].width, h = planes[0].height
    let n = w * h
    let rp = planes[0].p, gp = planes[1].p, bp = planes[2].p

    let bytesPerSample = bits / 8
    var data = Data(count: n * 3 * bytesPerSample)
    data.withUnsafeMutableBytes { raw in
        if bits == 16 {
            let out = raw.bindMemory(to: UInt16.self)
            for i in 0..<n {
                out[3 * i] = quantize16(rp[i])
                out[3 * i + 1] = quantize16(gp[i])
                out[3 * i + 2] = quantize16(bp[i])
            }
        } else {
            let out = raw.bindMemory(to: UInt8.self)
            for i in 0..<n {
                out[3 * i] = quantize8(rp[i])
                out[3 * i + 1] = quantize8(gp[i])
                out[3 * i + 2] = quantize8(bp[i])
            }
        }
    }

    let order: CGBitmapInfo = bits == 16 ? .byteOrder16Little : []
    let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue | order.rawValue)
    guard let provider = CGDataProvider(data: data as CFData),
          let image = CGImage(width: w, height: h, bitsPerComponent: bits, bitsPerPixel: bits * 3,
                              bytesPerRow: w * 3 * bytesPerSample,
                              space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
                              intent: .defaultIntent)
    else { throw StackAntError.exportFailed("cannot build a \(bits)-bit image for \(url.lastPathComponent)") }

    let directory = url.deletingLastPathComponent()
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
        throw StackAntError.exportFailed("cannot create \(directory.path): \(error.localizedDescription)")
    }
    let temp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    guard let destination = CGImageDestinationCreateWithURL(temp as CFURL, UTType.tiff.identifier as CFString, 1, nil)
    else { throw StackAntError.exportFailed("cannot create \(url.lastPathComponent)") }
    let properties: [CFString: Any] = [
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1],
    ]
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
        try? FileManager.default.removeItem(at: temp)
        throw StackAntError.exportFailed("could not write \(url.lastPathComponent)")
    }
    do {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
    } catch {
        try? FileManager.default.removeItem(at: temp)
        throw StackAntError.exportFailed("could not write \(url.lastPathComponent): \(error.localizedDescription)")
    }
}

@inline(__always)
func quantize16(_ v: Float) -> UInt16 {
    let x = v * 65535 + 0.5
    if !(x > 0) { return 0 }  // also catches NaN
    return x >= 65535 ? 65535 : UInt16(x)
}
