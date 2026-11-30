import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import StackAntEngine

/// The direct 8-bit luma path used for scoring must give exactly what the planar path gave.
@Suite("Direct 8-bit gray decode")
struct ReviewGrayTests {
    private func write(_ bytes: [UInt8], width: Int, height: Int, components: Int, alpha: CGImageAlphaInfo,
                       type: UTType, to url: URL) throws {
        let space = components >= 3 ? CGColorSpace(name: CGColorSpace.sRGB)! : CGColorSpaceCreateDeviceGray()
        let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
        let image = try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8 * components,
            bytesPerRow: width * components, space: space, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    private func reference(_ url: URL, maxEdge: Int) throws -> Plane {
        grayPlane(from: try decodePlanes(url).planes, maxEdge: maxEdge, quantize8Bit: true)
    }

    @Test(arguments: [(3, "tif"), (4, "png"), (1, "png"), (3, "png")])
    func matchesPlanarPath(components: Int, ext: String) throws {
        let w = 700, h = 333
        var rng = SystemRandomNumberGenerator()
        let bytes = (0..<(w * h * components)).map { _ in UInt8.random(in: 0...255, using: &rng) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stackant_graytest_\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("f.\(ext)")
        let alpha: CGImageAlphaInfo = components == 4 ? .last : .none
        let alphaBytes = components == 4 ? bytes.enumerated().map { $0.offset % 4 == 3 ? 255 : $0.element } : bytes
        try write(alphaBytes, width: w, height: h, components: components, alpha: alpha,
                  type: ext == "tif" ? .tiff : .png, to: url)
        for maxEdge in [0, 512] {
            let fast = try decodeGray(url, maxEdge: maxEdge, quantize8Bit: true)
            let slow = try reference(url, maxEdge: maxEdge)
            #expect(fast.width == slow.width && fast.height == slow.height)
            let same = (0..<fast.count).allSatisfy { fast.p[$0] == slow.p[$0] }
            #expect(same)
        }
    }
}
