import Accelerate
import Foundation

// Laplacian pyramid fusion (port of build/collapse_laplacian_pyramid and fuse_images).

/// Constants carried over from pyramid_stacker.py.
enum PyramidConstants {
    static let guidedEps: Float = 1e-4
    static let weightFloor: Float = 1e-8
    static let totalWeightFloor: Float = 1e-12
}

/// `max(3, floor(log2(min(h, w))) - 3)`
func autoPyramidDepth(width: Int, height: Int) -> Int {
    let shortest = max(1, min(width, height))
    let log2Floor = Int.bitWidth - 1 - shortest.leadingZeroBitCount
    return max(3, log2Floor - 3)
}

/// Returns [L_0 ... L_{levels-2}, G_{levels-1}]. With `levels == 1` the result is `[image]` itself.
func buildLaplacianPyramid(_ image: Plane, levels: Int) -> [Plane] {
    var gauss = [image]
    for _ in 1..<max(levels, 1) { gauss.append(pyrDown(gauss[gauss.count - 1])) }
    var pyramid: [Plane] = []
    pyramid.reserveCapacity(levels)
    for k in 0..<(gauss.count - 1) {
        let up = pyrUp(gauss[k + 1], width: gauss[k].width, height: gauss[k].height)
        // L_k = G_k - up, written into pyrUp's buffer to avoid another full-size allocation.
        vDSP_vsub(up.p, 1, gauss[k].p, 1, up.p, 1, vDSP_Length(up.count))
        pyramid.append(up)
    }
    pyramid.append(gauss[gauss.count - 1])
    return pyramid
}

func collapseLaplacianPyramid(_ pyramid: [Plane]) -> Plane {
    var current = pyramid[pyramid.count - 1]
    if pyramid.count == 1 { return current }
    for k in stride(from: pyramid.count - 2, through: 0, by: -1) {
        let target = pyramid[k]
        let up = pyrUp(current, width: target.width, height: target.height)
        addInPlace(up, target)
        current = up
    }
    return current
}

func maskPyramid(_ mask: Plane, levels: Int) -> [Plane] {
    var out = [mask]
    for _ in 1..<max(levels, 1) { out.append(pyrDown(out[out.count - 1])) }
    return out
}

/// One frame's contribution to the fusion: Laplacian bands already multiplied by the
/// per-level weight map, plus the weight maps themselves.
struct FramePayload: @unchecked Sendable {
    var bands: [[Plane]]   // [channel][level]
    var weights: [Plane]   // [level]
}

/// Builds the pyramid of `planes` (consumed: with a single level the input is modified),
/// scores every level with SML + guided filter and applies the weights.
func weightedPyramid(planes: [Plane], mask: Plane?, levels: Int, guidedRadius: Int) -> FramePayload {
    let pyr = planes.map { buildLaplacianPyramid($0, levels: levels) }
    let masks = mask.map { maskPyramid($0, levels: levels) }
    var weights: [Plane] = []
    weights.reserveCapacity(levels)
    for level in 0..<levels {
        let w = pyr[0][level].width, h = pyr[0][level].height
        let scratch = BoxScratch(width: w, height: h)
        let gray = grayPlane(r: pyr[0][level], g: pyr[1][level], b: pyr[2][level])
        let sml = computeSML(gray, scratch: scratch)
        let sw = guidedFilter(guide: gray, source: sml, radius: guidedRadius,
                              eps: PyramidConstants.guidedEps, scratch: scratch)
        let p = sw.p
        for i in 0..<sw.count { p[i] = max(p[i], 0) + PyramidConstants.weightFloor }
        if let masks { multiplyInPlace(sw, masks[level]) }
        for c in 0..<pyr.count { multiplyInPlace(pyr[c][level], sw) }
        weights.append(sw)
    }
    return FramePayload(bands: pyr, weights: weights)
}

/// Ordered accumulator. Frames are fused in index order so that results do not depend
/// on thread timing (float addition is not associative).
final class FusionAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Int: FramePayload?] = [:]
    private var nextIndex = 0
    private var fused: [[Plane]] = []
    private var totals: [Plane] = []
    private var committedCount = 0
    private var peakParkedCount = 0
    private(set) var contributed = 0
    private let onCommitted: @Sendable (Int) -> Void

    init(onCommitted: @escaping @Sendable (Int) -> Void) { self.onCommitted = onCommitted }

    /// `payload == nil` marks a frame that was dropped, so the sequence keeps moving.
    func submit(index: Int, payload: FramePayload?) {
        lock.lock()
        defer { lock.unlock() }
        pending[index] = .some(payload)
        while let entry = pending.removeValue(forKey: nextIndex) {
            if let payload = entry { absorb(payload) }
            nextIndex += 1
            committedCount += 1
            onCommitted(committedCount)
        }
        peakParkedCount = max(peakParkedCount, pending.count)
    }

    /// Frames fused so far (always a prefix of the index range).
    var committed: Int {
        lock.lock()
        defer { lock.unlock() }
        return committedCount
    }

    /// Most finished frames ever held while waiting for an earlier one.
    var peakParked: Int {
        lock.lock()
        defer { lock.unlock() }
        return peakParkedCount
    }

    private func absorb(_ payload: FramePayload) {
        contributed += 1
        if fused.isEmpty {
            fused = payload.bands
            totals = payload.weights
            return
        }
        for c in 0..<fused.count {
            for l in 0..<fused[c].count { addInPlace(fused[c][l], payload.bands[c][l]) }
        }
        for l in 0..<totals.count { addInPlace(totals[l], payload.weights[l]) }
    }

    /// Normalises per level and collapses each channel; nil when no frame contributed.
    func finish() -> [Plane]? {
        lock.lock()
        defer { lock.unlock() }
        guard !fused.isEmpty else { return nil }
        for l in 0..<totals.count {
            var floor = PyramidConstants.totalWeightFloor
            let t = totals[l]
            vDSP_vthr(t.p, 1, &floor, t.p, 1, vDSP_Length(t.count))
            for c in 0..<fused.count {
                let band = fused[c][l]
                vDSP_vdiv(t.p, 1, band.p, 1, band.p, 1, vDSP_Length(band.count))
            }
        }
        let channels = fused
        let result = ResultBox(count: channels.count)
        DispatchQueue.concurrentPerform(iterations: channels.count) { c in
            result.set(c, collapseLaplacianPyramid(channels[c]))
        }
        fused = []
        totals = []
        return result.planes
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Plane?]
    init(count: Int) { storage = Array(repeating: nil, count: count) }
    func set(_ index: Int, _ plane: Plane) {
        lock.lock()
        storage[index] = plane
        lock.unlock()
    }
    var planes: [Plane] { storage.compactMap { $0 } }
}
