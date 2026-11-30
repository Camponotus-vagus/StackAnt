import Accelerate
import Foundation

// Image-processing kernels ported from the Python stacker. Border handling and
// rounding behaviour follow OpenCV 4.x so results can be compared with the
// original implementation (goldens in the tests were generated with cv2).

// MARK: - Pyramid steps

/// cv2.pyrDown: 5-tap [1 4 6 4 1]/16 Gaussian with BORDER_REFLECT_101, keep even rows/columns.
func pyrDown(_ src: Plane) -> Plane {
    let w = src.width, h = src.height
    let dw = (w + 1) / 2, dh = (h + 1) / 2
    let dst = Plane(width: dw, height: dh, zero: false)
    let tmp = UnsafeMutablePointer<Float>.allocate(capacity: dw * h)
    defer { tmp.deallocate() }

    // Interior destination columns need no border mapping (x-2 >= 0 and x+2 <= w-1).
    let interiorLo = 1
    let interiorHi = max(interiorLo, min(dw, (w - 3) / 2 + 1))
    for y in 0..<h {
        let s = src.p + y * w
        let t = tmp + y * dw
        @inline(__always) func edge(_ i: Int) {
            let x = 2 * i
            t[i] = s[reflect101(x - 2, w)] + 4 * s[reflect101(x - 1, w)] + 6 * s[x]
                + 4 * s[reflect101(x + 1, w)] + s[reflect101(x + 2, w)]
        }
        edge(0)
        if interiorHi > interiorLo {
            for i in interiorLo..<interiorHi {
                let x = 2 * i
                t[i] = s[x - 2] + 4 * s[x - 1] + 6 * s[x] + 4 * s[x + 1] + s[x + 2]
            }
        }
        if dw > 1 {
            for i in max(interiorHi, 1)..<dw { edge(i) }
        }
    }

    let k: Float = 1.0 / 256.0
    for j in 0..<dh {
        let y = 2 * j
        let r0 = tmp + reflect101(y - 2, h) * dw
        let r1 = tmp + reflect101(y - 1, h) * dw
        let r2 = tmp + y * dw
        let r3 = tmp + reflect101(y + 1, h) * dw
        let r4 = tmp + reflect101(y + 2, h) * dw
        let o = dst.p + j * dw
        for x in 0..<dw {
            o[x] = (r0[x] + r4[x] + 4 * (r1[x] + r3[x]) + 6 * r2[x]) * k
        }
    }
    return dst
}

/// cv2.pyrUp with explicit destination size (2w or 2w-1, same for height).
/// OpenCV mirrors the top/left border (index -1 reads 1) but replicates the
/// bottom/right one; the golden tests pin this down.
func pyrUp(_ src: Plane, width dw: Int, height dh: Int) -> Plane {
    let w = src.width, h = src.height
    precondition(abs(dw - 2 * w) == dw % 2 && abs(dh - 2 * h) == dh % 2, "pyrUp: invalid destination size")
    let dst = Plane(width: dw, height: dh, zero: false)
    let tmp = UnsafeMutablePointer<Float>.allocate(capacity: dw * h)
    defer { tmp.deallocate() }

    @inline(__always) func mapIndex(_ i: Int, _ n: Int) -> Int { min(i < 0 ? -i : i, n - 1) }

    for y in 0..<h {
        let s = src.p + y * w
        let t = tmp + y * dw
        @inline(__always) func put(_ i: Int) {
            let a = s[mapIndex(i - 1, w)], b = s[i], c = s[mapIndex(i + 1, w)]
            let x = 2 * i
            t[x] = a + 6 * b + c
            if x + 1 < dw { t[x + 1] = 4 * (b + c) }
        }
        put(0)
        if w > 2 {
            for i in 1..<(w - 1) {
                let a = s[i - 1], b = s[i], c = s[i + 1]
                let x = 2 * i
                t[x] = a + 6 * b + c
                t[x + 1] = 4 * (b + c)
            }
        }
        if w > 1 { put(w - 1) }
    }

    let k: Float = 1.0 / 64.0
    for y in 0..<dh {
        let o = dst.p + y * dw
        if y % 2 == 0 {
            let j = y / 2
            let ra = tmp + mapIndex(j - 1, h) * dw
            let rb = tmp + j * dw
            let rc = tmp + mapIndex(j + 1, h) * dw
            for x in 0..<dw { o[x] = (ra[x] + 6 * rb[x] + rc[x]) * k }
        } else {
            let j = (y - 1) / 2
            let ra = tmp + j * dw
            let rb = tmp + mapIndex(j + 1, h) * dw
            for x in 0..<dw { o[x] = 4 * (ra[x] + rb[x]) * k }
        }
    }
    return dst
}

// MARK: - Box filter

enum BorderMode { case reflect101, reflect }

/// Reusable row buffer for `boxSum`, so a guided filter does not reallocate it six times.
final class BoxScratch {
    let rows: Plane
    init(width: Int, height: Int) { rows = Plane(width: width, height: height, zero: false) }
}

/// Windowed sum over (2r+1)x(2r+1) multiplied by `scale`. Sliding sums use Double
/// accumulators: a Float running sum drifts by ~1e-6 relative to the largest value
/// in the row, which would swamp the small weights of flat regions.
func boxSum(_ src: Plane, into dst: Plane, radius r: Int, border: BorderMode, scale: Float, scratch: BoxScratch) {
    let w = src.width, h = src.height
    precondition(dst.width == w && dst.height == h && scratch.rows.width == w && scratch.rows.height == h)
    @inline(__always) func map(_ i: Int, _ n: Int) -> Int {
        border == .reflect101 ? reflect101(i, n) : reflectEdge(i, n)
    }

    let pad = UnsafeMutablePointer<Float>.allocate(capacity: w + 2 * r)
    defer { pad.deallocate() }
    let t = scratch.rows
    let window = 2 * r + 1
    for y in 0..<h {
        let s = src.p + y * w
        (pad + r).update(from: s, count: w)
        for k in 0..<r {
            pad[k] = s[map(k - r, w)]
            pad[r + w + k] = s[map(w + k, w)]
        }
        var acc = 0.0
        for k in 0..<window { acc += Double(pad[k]) }
        let o = t.p + y * w
        o[0] = Float(acc)
        if w > 1 {
            for x in 1..<w {
                acc += Double(pad[x + 2 * r]) - Double(pad[x - 1])
                o[x] = Float(acc)
            }
        }
    }

    let acc = UnsafeMutablePointer<Double>.allocate(capacity: w)
    defer { acc.deallocate() }
    acc.initialize(repeating: 0, count: w)
    for k in -r...r {
        let row = t.p + map(k, h) * w
        for x in 0..<w { acc[x] += Double(row[x]) }
    }
    let scaleD = Double(scale)
    for y in 0..<h {
        if y > 0 {
            let add = t.p + map(y + r, h) * w
            let sub = t.p + map(y - 1 - r, h) * w
            for x in 0..<w { acc[x] += Double(add[x]) - Double(sub[x]) }
        }
        let o = dst.p + y * w
        for x in 0..<w { o[x] = Float(acc[x] * scaleD) }
    }
}

// MARK: - Sharpness map and guided filter

/// Sum-Modified-Laplacian: |d2x| + |d2y| over a 7x7 window (reflect-101 borders).
func computeSML(_ gray: Plane, scratch: BoxScratch) -> Plane {
    let w = gray.width, h = gray.height
    let s = Plane(width: w, height: h, zero: false)
    for y in 0..<h {
        let row = gray.p + y * w
        let up = gray.p + reflect101(y - 1, h) * w
        let down = gray.p + reflect101(y + 1, h) * w
        let o = s.p + y * w
        @inline(__always) func at(_ x: Int) {
            let c = row[x]
            let dx = abs(2 * c - row[reflect101(x - 1, w)] - row[reflect101(x + 1, w)])
            let dy = abs(2 * c - up[x] - down[x])
            o[x] = dx + dy
        }
        at(0)
        if w > 2 {
            for x in 1..<(w - 1) {
                let c = row[x]
                o[x] = abs(2 * c - row[x - 1] - row[x + 1]) + abs(2 * c - up[x] - down[x])
            }
        }
        if w > 1 { at(w - 1) }
    }
    let out = Plane(width: w, height: h, zero: false)
    boxSum(s, into: out, radius: 3, border: .reflect101, scale: 1, scratch: scratch)
    return out
}

/// He et al. guided filter with a single-channel guide, matching cv2.ximgproc.guidedFilter
/// (mean filters use BORDER_REFLECT and always divide by the full window area).
func guidedFilter(guide: Plane, source: Plane, radius r: Int, eps: Float, scratch: BoxScratch) -> Plane {
    let w = guide.width, h = guide.height
    let n = w * h
    let scale = 1 / Float((2 * r + 1) * (2 * r + 1))
    let meanI = Plane(width: w, height: h, zero: false)
    let meanP = Plane(width: w, height: h, zero: false)
    let c1 = Plane(width: w, height: h, zero: false)
    let c2 = Plane(width: w, height: h, zero: false)
    let t = Plane(width: w, height: h, zero: false)
    let vn = vDSP_Length(n)

    boxSum(guide, into: meanI, radius: r, border: .reflect, scale: scale, scratch: scratch)
    boxSum(source, into: meanP, radius: r, border: .reflect, scale: scale, scratch: scratch)
    vDSP_vmul(guide.p, 1, guide.p, 1, t.p, 1, vn)
    boxSum(t, into: c1, radius: r, border: .reflect, scale: scale, scratch: scratch)
    vDSP_vmul(guide.p, 1, source.p, 1, t.p, 1, vn)
    boxSum(t, into: c2, radius: r, border: .reflect, scale: scale, scratch: scratch)

    let mi = meanI.p, mp = meanP.p, a = c1.p, b = c2.p
    for i in 0..<n {
        let varI = a[i] - mi[i] * mi[i]
        let cov = b[i] - mi[i] * mp[i]
        let ai = cov / (varI + eps)
        a[i] = ai
        b[i] = mp[i] - ai * mi[i]
    }
    boxSum(c1, into: meanP, radius: r, border: .reflect, scale: scale, scratch: scratch)
    boxSum(c2, into: t, radius: r, border: .reflect, scale: scale, scratch: scratch)
    let meanA = meanP.p, meanB = t.p, g = guide.p
    for i in 0..<n { meanB[i] += meanA[i] * g[i] }
    return t
}

// MARK: - Colour and arithmetic helpers

/// cv2.COLOR_RGB2GRAY on float data.
func grayPlane(r: Plane, g: Plane, b: Plane) -> Plane {
    let out = Plane(width: r.width, height: r.height, zero: false)
    let n = r.count
    let rp = r.p, gp = g.p, bp = b.p, o = out.p
    for i in 0..<n { o[i] = rp[i] * 0.299 + gp[i] * 0.587 + bp[i] * 0.114 }
    return out
}

/// a += b
func addInPlace(_ a: Plane, _ b: Plane) {
    vDSP_vadd(a.p, 1, b.p, 1, a.p, 1, vDSP_Length(a.count))
}

/// a *= b
func multiplyInPlace(_ a: Plane, _ b: Plane) {
    vDSP_vmul(a.p, 1, b.p, 1, a.p, 1, vDSP_Length(a.count))
}

// MARK: - Area resampling

/// Per-axis table of source ranges and weights for INTER_AREA style averaging.
struct AreaTable {
    var starts: [Int]
    var offsets: [Int]
    var weights: [Float]

    init(source: Int, destination: Int) {
        let scale = Double(source) / Double(destination)
        starts = []
        offsets = [0]
        weights = []
        starts.reserveCapacity(destination)
        for i in 0..<destination {
            let a = Double(i) * scale
            let b = min(Double(i + 1) * scale, Double(source))
            let first = min(Int(a.rounded(.down)), source - 1)
            let last = min(max(Int(b.rounded(.up)) - 1, first), source - 1)
            var total = 0.0
            var local: [Double] = []
            for k in first...last {
                let overlap = max(min(b, Double(k + 1)) - max(a, Double(k)), 0)
                local.append(overlap)
                total += overlap
            }
            if total <= 0 { local = [1]; total = 1 }
            starts.append(first)
            for v in local { weights.append(Float(v / total)) }
            offsets.append(weights.count)
        }
    }
}

/// Box-area average to `width`x`height` (cv2.INTER_AREA semantics for downscaling).
func resizeArea(_ src: Plane, width dw: Int, height dh: Int) -> Plane {
    if dw == src.width && dh == src.height { return src.copy() }
    let w = src.width, h = src.height
    let xt = AreaTable(source: w, destination: dw)
    let yt = AreaTable(source: h, destination: dh)
    let mid = Plane(width: dw, height: h, zero: false)
    xt.weights.withUnsafeBufferPointer { wt in
        for y in 0..<h {
            let s = src.p + y * w
            let o = mid.p + y * dw
            for x in 0..<dw {
                var acc: Float = 0
                let start = xt.starts[x]
                let lo = xt.offsets[x], hi = xt.offsets[x + 1]
                for k in lo..<hi { acc += wt[k] * s[start + k - lo] }
                o[x] = acc
            }
        }
    }
    let dst = Plane(width: dw, height: dh, zero: true)
    yt.weights.withUnsafeBufferPointer { wt in
        for y in 0..<dh {
            let o = dst.p + y * dw
            let start = yt.starts[y]
            let lo = yt.offsets[y], hi = yt.offsets[y + 1]
            for k in lo..<hi {
                let row = mid.p + (start + k - lo) * dw
                let weight = wt[k]
                for x in 0..<dw { o[x] += weight * row[x] }
            }
        }
    }
    return dst
}
