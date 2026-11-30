import Foundation
import StackAntCore
import Testing
@testable import StackAntEngine

enum TestSupport {
    static func golden(_ name: String) -> (shape: [Int], values: [Float]) {
        guard let entry = Golden.arrays[name], let data = Data(base64Encoded: entry.base64) else {
            fatalError("missing golden \(name)")
        }
        let values = data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
        return (entry.shape, values)
    }

    static func plane(_ name: String) -> Plane {
        let (shape, values) = golden(name)
        precondition(shape.count == 2)
        let p = Plane(width: shape[1], height: shape[0], zero: false)
        p.p.update(from: values, count: values.count)
        return p
    }

    /// HxWx3 golden to three planes.
    static func rgbPlanes(_ name: String) -> [Plane] {
        let (shape, values) = golden(name)
        let h = shape[0], w = shape[1]
        let planes = (0..<3).map { _ in Plane(width: w, height: h, zero: false) }
        for i in 0..<(w * h) {
            for c in 0..<3 { planes[c].p[i] = values[3 * i + c] }
        }
        return planes
    }

    static func values(_ p: Plane) -> [Float] { Array(UnsafeBufferPointer(start: p.p, count: p.count)) }

    static func maxAbsDiff(_ a: [Float], _ b: [Float]) -> Float {
        precondition(a.count == b.count, "length mismatch \(a.count) vs \(b.count)")
        var m: Float = 0
        for i in 0..<a.count { m = max(m, abs(a[i] - b[i])) }
        return m
    }

    static func meanAbsDiff(_ a: [Float], _ b: [Float]) -> Double {
        var s = 0.0
        for i in 0..<a.count { s += Double(abs(a[i] - b[i])) }
        return s / Double(a.count)
    }

    static func tempDirectory(_ name: String = "engine") throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stackant-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Synthetic imagery

    private static func hash(_ x: Int, _ y: Int, _ seed: Int) -> Float {
        var h = UInt64(bitPattern: Int64(x &* 73856093 ^ y &* 19349663 ^ seed &* 83492791))
        h ^= h >> 33
        h = h &* 0xff51afd7ed558ccd
        h ^= h >> 33
        h = h &* 0xc4ceb9fe1a85ec53
        h ^= h >> 33
        return Float(h & 0xFFFFFF) / Float(0x1000000)
    }

    /// Multi-octave value noise in 0...1 with plenty of fine detail.
    static func texture(width: Int, height: Int, seed: Int, channel: Int = 0) -> Plane {
        let out = Plane(width: width, height: height, zero: true)
        let octaves: [(cell: Int, amp: Float)] = [(64, 1.0), (32, 0.7), (16, 0.5), (8, 0.4), (4, 0.3), (2, 0.2)]
        var total: Float = 0
        for (cell, amp) in octaves {
            total += amp
            for y in 0..<height {
                let fy = Float(y) / Float(cell)
                let y0 = Int(fy), ty = fy - Float(y0)
                for x in 0..<width {
                    let fx = Float(x) / Float(cell)
                    let x0 = Int(fx), tx = fx - Float(x0)
                    let s = seed * 31 + channel * 7 + cell
                    let a = hash(x0, y0, s), b = hash(x0 + 1, y0, s), c = hash(x0, y0 + 1, s), d = hash(x0 + 1, y0 + 1, s)
                    let top = a + (b - a) * tx, bottom = c + (d - c) * tx
                    out.p[y * width + x] += amp * (top + (bottom - top) * ty)
                }
            }
        }
        let k = 1 / total
        for i in 0..<out.count { out.p[i] *= k }
        return out
    }

    static func rgbTexture(width: Int, height: Int, seed: Int) -> [Plane] {
        (0..<3).map { texture(width: width, height: height, seed: seed, channel: $0) }
    }

    static func blurred(_ p: Plane, radius: Int) -> Plane {
        let out = Plane(width: p.width, height: p.height, zero: false)
        let scratch = BoxScratch(width: p.width, height: p.height)
        boxSum(p, into: out, radius: radius, border: .reflect, scale: 1 / Float((2 * radius + 1) * (2 * radius + 1)), scratch: scratch)
        return out
    }

    static func writeFrame(_ planes: [Plane], to url: URL, bits: Int = 16) throws {
        try writeTIFF(planes: planes, bits: bits, to: url)
    }

    static func meanAbsError(_ a: Plane, _ b: Plane, xRange: Range<Int>, yRange: Range<Int>) -> Double {
        var s = 0.0
        var n = 0.0
        for y in yRange {
            for x in xRange {
                s += Double(abs(a.p[y * a.width + x] - b.p[y * b.width + x]))
                n += 1
            }
        }
        return s / n
    }
}
