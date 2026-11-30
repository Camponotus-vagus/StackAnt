import Foundation
import StackAntCore

/// Single-channel Float32 raster with manually managed, 64-byte aligned storage.
///
/// Every algorithm in the engine works on planar float data in [0, 1] (the same
/// working space as the Python stacker). Planes are only ever mutated by the one
/// task that owns them, which is why `@unchecked Sendable` is safe here.
final class Plane: @unchecked Sendable {
    let width: Int
    let height: Int
    let p: UnsafeMutablePointer<Float>

    var count: Int { width * height }

    init(width: Int, height: Int, zero: Bool = true) {
        precondition(width > 0 && height > 0, "Plane needs positive dimensions")
        self.width = width
        self.height = height
        let n = width * height
        let raw = UnsafeMutableRawPointer.allocate(byteCount: n * MemoryLayout<Float>.stride, alignment: 64)
        p = raw.bindMemory(to: Float.self, capacity: n)
        if zero { p.update(repeating: 0, count: n) }
    }

    deinit { UnsafeMutableRawPointer(p).deallocate() }

    func copy() -> Plane {
        let out = Plane(width: width, height: height, zero: false)
        out.p.update(from: p, count: count)
        return out
    }

    func fill(_ value: Float) { p.update(repeating: value, count: count) }

    func row(_ y: Int) -> UnsafeMutablePointer<Float> { p + y * width }
}

extension Plane {
    /// Splits interleaved RGB into three planes.
    static func planes(from image: RGBImage) -> [Plane] {
        let r = Plane(width: image.width, height: image.height, zero: false)
        let g = Plane(width: image.width, height: image.height, zero: false)
        let b = Plane(width: image.width, height: image.height, zero: false)
        image.pixels.withUnsafeBufferPointer { src in
            let n = image.width * image.height
            let rp = r.p, gp = g.p, bp = b.p
            for i in 0..<n {
                rp[i] = src[3 * i]
                gp[i] = src[3 * i + 1]
                bp[i] = src[3 * i + 2]
            }
        }
        return [r, g, b]
    }

    /// Interleaves three planes of identical size.
    static func interleave(_ planes: [Plane]) -> RGBImage {
        precondition(planes.count == 3)
        let w = planes[0].width, h = planes[0].height
        let n = w * h
        let rp = planes[0].p, gp = planes[1].p, bp = planes[2].p
        let pixels = [Float](unsafeUninitializedCapacity: n * 3) { buf, initialized in
            for i in 0..<n {
                buf[3 * i] = rp[i]
                buf[3 * i + 1] = gp[i]
                buf[3 * i + 2] = bp[i]
            }
            initialized = n * 3
        }
        return RGBImage(width: w, height: h, pixels: pixels)
    }
}

/// Index mapping for out-of-range coordinates, matching OpenCV border modes.
@inline(__always)
func reflect101(_ index: Int, _ n: Int) -> Int {
    if n == 1 { return 0 }
    var i = index
    while i < 0 || i >= n { i = i < 0 ? -i : 2 * (n - 1) - i }
    return i
}

/// OpenCV BORDER_REFLECT (the edge pixel is duplicated), used by the guided filter.
@inline(__always)
func reflectEdge(_ index: Int, _ n: Int) -> Int {
    var i = index
    while i < 0 || i >= n { i = i < 0 ? -i - 1 : 2 * n - 1 - i }
    return i
}

/// Runs `body` over `0..<count` in parallel on the calling thread's pool.
@inline(__always)
func parallelFor(_ count: Int, _ body: @Sendable (Int) -> Void) {
    DispatchQueue.concurrentPerform(iterations: count, execute: body)
}
