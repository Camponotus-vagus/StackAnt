import CoreGraphics
import Foundation
import Vision

// Frame alignment on top of Vision image registration.
//
// Convention used throughout: a `Mat3` maps REFERENCE pixel coordinates to MOVING
// pixel coordinates (top-left origin, pixel index space). That is the matrix that
// cv2.warpAffine / warpPerspective take together with WARP_INVERSE_MAP, so
// `warpInverse` below samples moving(M * (x, y)) for every reference pixel (x, y).

/// 3x3 matrix, row-major.
struct Mat3: Sendable, Equatable {
    var m: [Double]

    init(_ m: [Double]) {
        precondition(m.count == 9)
        self.m = m
    }

    static let identity = Mat3([1, 0, 0, 0, 1, 0, 0, 0, 1])

    subscript(row: Int, col: Int) -> Double { m[row * 3 + col] }

    static func * (a: Mat3, b: Mat3) -> Mat3 {
        var out = [Double](repeating: 0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 {
                out[r * 3 + c] = a[r, 0] * b[0, c] + a[r, 1] * b[1, c] + a[r, 2] * b[2, c]
            }
        }
        return Mat3(out)
    }

    var determinant: Double {
        m[0] * (m[4] * m[8] - m[5] * m[7]) - m[1] * (m[3] * m[8] - m[5] * m[6]) + m[2] * (m[3] * m[7] - m[4] * m[6])
    }

    func inverted() -> Mat3? {
        let det = determinant
        guard abs(det) > 1e-12 else { return nil }
        let inv = [
            m[4] * m[8] - m[5] * m[7], m[2] * m[7] - m[1] * m[8], m[1] * m[5] - m[2] * m[4],
            m[5] * m[6] - m[3] * m[8], m[0] * m[8] - m[2] * m[6], m[2] * m[3] - m[0] * m[5],
            m[3] * m[7] - m[4] * m[6], m[1] * m[6] - m[0] * m[7], m[0] * m[4] - m[1] * m[3],
        ].map { $0 / det }
        return Mat3(inv)
    }

    func normalized() -> Mat3? {
        guard abs(m[8]) > 1e-12 else { return nil }
        return Mat3(m.map { $0 / m[8] })
    }

    func apply(x: Double, y: Double) -> (Double, Double) {
        let w = m[6] * x + m[7] * y + m[8]
        return ((m[0] * x + m[1] * y + m[2]) / w, (m[3] * x + m[4] * y + m[5]) / w)
    }

    var isAffine: Bool { m[6] == 0 && m[7] == 0 && m[8] == 1 }

    static func translation(_ tx: Double, _ ty: Double) -> Mat3 { Mat3([1, 0, tx, 0, 1, ty, 0, 0, 1]) }

    /// Maps full-resolution pixel coordinates to those of a copy resized to `down` (centre-aligned, like INTER_AREA).
    static func scaling(fromWidth fw: Int, height fh: Int, toWidth dw: Int, height dh: Int) -> Mat3 {
        let sx = Double(dw) / Double(fw), sy = Double(dh) / Double(fh)
        return Mat3([sx, 0, 0.5 * sx - 0.5, 0, sy, 0.5 * sy - 0.5, 0, 0, 1])
    }
}

// MARK: - Plausibility (same limits as _warp_is_plausible in the Python stacker)

enum WarpLimits {
    static let minScale = 0.8
    static let maxScale = 1.25
    static let maxRotationDegrees = 10.0
    static let maxAnisotropy = 1.15
    /// Perspective terms may change the local scale by at most this fraction across the frame.
    static let maxPerspective = 0.08
    /// Pure translations beyond this fraction of the long edge are not focus-pull motion.
    static let maxTranslationFraction = 0.25
    /// Minimum zero-mean correlation between the reference and the warped frame (coarse scale).
    static let minCorrelation = 0.5
}

func linearPartIsPlausible(a: Double, b: Double, c: Double, d: Double) -> Bool {
    let det = a * d - b * c
    if !(det > 0) { return false }
    let scale = det.squareRoot()
    if scale < WarpLimits.minScale || scale > WarpLimits.maxScale { return false }
    if abs(atan2(c - b, a + d) * 180 / .pi) > WarpLimits.maxRotationDegrees { return false }
    let traceSq = a * a + b * b + c * c + d * d
    let disc = max(traceSq * traceSq - 4 * det * det, 0).squareRoot()
    let sMaxSq = (traceSq + disc) / 2
    let sMinSq = (traceSq - disc) / 2
    if sMinSq <= 0 { return false }
    return (sMaxSq / sMinSq).squareRoot() <= WarpLimits.maxAnisotropy
}

/// Checks a reference-to-moving homography in full-resolution coordinates.
func homographyIsPlausible(_ h: Mat3, width: Int, height: Int) -> Bool {
    guard h.m.allSatisfy(\.isFinite), let n = h.normalized() else { return false }
    if abs(n[2, 0]) * Double(width) > WarpLimits.maxPerspective { return false }
    if abs(n[2, 1]) * Double(height) > WarpLimits.maxPerspective { return false }
    // Jacobian at the frame centre: (A - f(p) * g^T) / (g.p + 1).
    let cx = Double(width - 1) / 2, cy = Double(height - 1) / 2
    let w = n[2, 0] * cx + n[2, 1] * cy + 1
    guard w > 0.5 else { return false }
    let (fx, fy) = n.apply(x: cx, y: cy)
    let a = (n[0, 0] - fx * n[2, 0]) / w
    let b = (n[0, 1] - fx * n[2, 1]) / w
    let c = (n[1, 0] - fy * n[2, 0]) / w
    let d = (n[1, 1] - fy * n[2, 1]) / w
    return linearPartIsPlausible(a: a, b: b, c: c, d: d)
}

/// Largest displacement (in pixels) the warp produces at the frame corners.
func maxCornerDisplacement(_ h: Mat3, width: Int, height: Int) -> Double {
    var worst = 0.0
    for (x, y) in [(0.0, 0.0), (Double(width - 1), 0), (0, Double(height - 1)), (Double(width - 1), Double(height - 1))] {
        let (u, v) = h.apply(x: x, y: y)
        worst = max(worst, hypot(u - x, v - y))
    }
    return worst
}

// MARK: - Warping

/// Samples `moving(M * (x, y))` for every pixel of a `width`x`height` grid: bilinear with
/// replicated borders for the colour planes (a black fill would create a hard edge whose
/// high sharpness wins the fusion), and a nearest/constant-0 validity mask like the Python
/// version. The mask is nil when every pixel is covered.
func warpInverse(planes: [Plane], matrix m: Mat3, width: Int, height: Int) -> (planes: [Plane], mask: Plane?) {
    let sw = planes[0].width, sh = planes[0].height
    let out = planes.map { _ in Plane(width: width, height: height, zero: false) }
    let mask = Plane(width: width, height: height, zero: false)
    let affine = m.isAffine
    let m00 = m[0, 0], m01 = m[0, 1], m02 = m[0, 2]
    let m10 = m[1, 0], m11 = m[1, 1], m12 = m[1, 2]
    let m20 = m[2, 0], m21 = m[2, 1], m22 = m[2, 2]
    let maxU = Double(sw - 1), maxV = Double(sh - 1)
    let src = planes.map { $0.p }
    let dst = out.map { $0.p }
    var invalid = 0
    for y in 0..<height {
        let yd = Double(y)
        let rowOffset = y * width
        for x in 0..<width {
            let xd = Double(x)
            var u = m00 * xd + m01 * yd + m02
            var v = m10 * xd + m11 * yd + m12
            if !affine {
                let w = m20 * xd + m21 * yd + m22
                u /= w
                v /= w
            }
            let ix = Int((u + 0.5).rounded(.down)), iy = Int((v + 0.5).rounded(.down))
            let valid = u.isFinite && v.isFinite && ix >= 0 && ix < sw && iy >= 0 && iy < sh
            mask.p[rowOffset + x] = valid ? 1 : 0
            if !valid { invalid += 1 }
            let uc = u.isFinite ? min(max(u, 0), maxU) : 0
            let vc = v.isFinite ? min(max(v, 0), maxV) : 0
            let x0 = Int(uc), y0 = Int(vc)
            let x1 = min(x0 + 1, sw - 1), y1 = min(y0 + 1, sh - 1)
            let fx = Float(uc - Double(x0)), fy = Float(vc - Double(y0))
            let w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy), w01 = (1 - fx) * fy, w11 = fx * fy
            let i00 = y0 * sw + x0, i10 = y0 * sw + x1, i01 = y1 * sw + x0, i11 = y1 * sw + x1
            for c in 0..<src.count {
                let s = src[c]
                dst[c][rowOffset + x] = w00 * s[i00] + w10 * s[i10] + w01 * s[i01] + w11 * s[i11]
            }
        }
    }
    return (out, invalid == 0 ? nil : mask)
}

// MARK: - Registration

/// Reference-side data prepared once per stack run.
final class AlignmentReference: Sendable {
    let fullWidth: Int
    let fullHeight: Int
    let downWidth: Int
    let downHeight: Int
    let image: CGImage
    let coarse: Plane

    static let registrationMaxEdge = 1024
    static let coarseMaxEdge = 256

    init?(referenceGray gray: Plane) {
        fullWidth = gray.width
        fullHeight = gray.height
        let (dw, dh) = Self.size(width: gray.width, height: gray.height, maxEdge: Self.registrationMaxEdge)
        downWidth = dw
        downHeight = dh
        let down = resizeArea(gray, width: dw, height: dh)
        guard let cg = Self.makeGrayImage(down) else { return nil }
        image = cg
        let (cw, ch) = Self.size(width: dw, height: dh, maxEdge: Self.coarseMaxEdge)
        coarse = resizeArea(down, width: cw, height: ch)
    }

    static func size(width: Int, height: Int, maxEdge: Int) -> (Int, Int) {
        let longest = max(width, height)
        guard longest > maxEdge else { return (width, height) }
        let s = Double(maxEdge) / Double(longest)
        return (max(1, Int((Double(width) * s).rounded())), max(1, Int((Double(height) * s).rounded())))
    }

    static func makeGrayImage(_ plane: Plane) -> CGImage? {
        let w = plane.width, h = plane.height
        var bytes = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) { bytes[i] = quantize8(plane.p[i]) }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                       space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

enum AlignmentKind: String, Sendable { case identity, homography, translation }

struct AlignmentEstimate: Sendable {
    var matrix: Mat3
    var kind: AlignmentKind
    var correlation: Double
}

enum Alignment {
    /// Vision's lower-left origin means the matrix it returns has to be conjugated by a vertical flip.
    private static func flipped(_ w: Mat3, height: Int) -> Mat3 {
        let t = Mat3([1, 0, 0, 0, -1, Double(height), 0, 0, 1])
        return t * w * t
    }

    /// Registers `movingGray` (full-resolution, 0...1) against the reference.
    /// Tries a homography first, then a pure translation; returns nil when neither is
    /// plausible and well correlated (the frame is then dropped by the caller).
    static func estimate(reference: AlignmentReference, movingGray: Plane) async throws -> AlignmentEstimate? {
        let dw = reference.downWidth, dh = reference.downHeight
        let down = resizeArea(movingGray, width: dw, height: dh)
        guard let movingImage = AlignmentReference.makeGrayImage(down) else { return nil }
        let coarse = resizeArea(down, width: reference.coarse.width, height: reference.coarse.height)

        let toDown = Mat3.scaling(fromWidth: reference.fullWidth, height: reference.fullHeight, toWidth: dw, height: dh)
        guard let fromDown = toDown.inverted() else { return nil }
        let toCoarse = Mat3.scaling(fromWidth: dw, height: dh, toWidth: coarse.width, height: coarse.height)
        guard let fromCoarse = toCoarse.inverted() else { return nil }

        func fullMatrix(fromDownMatrix h: Mat3) -> Mat3 { fromDown * h * toDown }

        func evaluate(_ downMatrix: Mat3, kind: AlignmentKind, plausible: (Mat3) -> Bool) -> AlignmentEstimate? {
            let full = fullMatrix(fromDownMatrix: downMatrix)
            guard plausible(full) else { return nil }
            let coarseMatrix = toCoarse * downMatrix * fromCoarse
            let corr = correlation(reference: reference.coarse, moving: coarse, matrix: coarseMatrix)
            guard corr >= WarpLimits.minCorrelation else { return nil }
            return AlignmentEstimate(matrix: full, kind: kind, correlation: corr)
        }

        if let w = try await homography(reference: reference.image, moving: movingImage) {
            let downMatrix = flipped(w, height: dh).normalized() ?? .identity
            if let found = evaluate(downMatrix, kind: .homography, plausible: {
                homographyIsPlausible($0, width: reference.fullWidth, height: reference.fullHeight)
            }) {
                return found
            }
        }
        if let (tx, ty) = try await translation(reference: reference.image, moving: movingImage) {
            let downMatrix = flipped(Mat3.translation(tx, ty), height: dh)
            let limit = WarpLimits.maxTranslationFraction * Double(max(reference.fullWidth, reference.fullHeight))
            if let found = evaluate(downMatrix, kind: .translation, plausible: {
                maxCornerDisplacement($0, width: reference.fullWidth, height: reference.fullHeight) <= limit
            }) {
                return found
            }
        }
        return nil
    }

    /// Vision runs on its own serial queue, one request at a time, and callers await it.
    ///
    /// Called straight from the stacker's workers, Vision blocked cooperative threads while its
    /// internal parallel work was queued behind them on the same saturated pool: a 160 s stall,
    /// or a permanent hang once requests outnumbered the pool. Under that contention it also
    /// returned different matrices for some frames (a cold run fell back to translation, max
    /// output diff ~2000/65535 between identical runs). Serial requests on a GCD queue give the
    /// same matrices on every run.
    private static let visionQueue = DispatchQueue(label: "StackAnt.vision-registration", qos: .userInitiated)

    private static func onVisionQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            visionQueue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    /// Reference-to-moving homography in Vision's coordinates (lower-left origin), or nil.
    static func homography(reference: CGImage, moving: CGImage) async throws -> Mat3? {
        try await onVisionQueue {
            let request = VNHomographicImageRegistrationRequest(targetedCGImage: reference, options: [:])
            try VNImageRequestHandler(cgImage: moving, options: [:]).perform([request])
            guard let observation = request.results?.first else { return nil }
            let w = observation.warpTransform
            let rows = (0..<3).flatMap { r in (0..<3).map { c in Double(w[c][r]) } }
            return Mat3(rows)
        }
    }

    static func translation(reference: CGImage, moving: CGImage) async throws -> (Double, Double)? {
        let t: CGAffineTransform? = try await onVisionQueue {
            let request = VNTranslationalImageRegistrationRequest(targetedCGImage: reference, options: [:])
            try VNImageRequestHandler(cgImage: moving, options: [:]).perform([request])
            return (request.results?.first as? VNImageTranslationAlignmentObservation)?.alignmentTransform
        }
        return t.map { (Double($0.tx), Double($0.ty)) }
    }

    /// Zero-mean normalised correlation between `reference` and `moving` sampled through
    /// `matrix` (reference pixel -> moving pixel), over the pixels the warp covers.
    static func correlation(reference: Plane, moving: Plane, matrix: Mat3) -> Double {
        let (warped, mask) = warpInverse(planes: [moving], matrix: matrix, width: reference.width, height: reference.height)
        let n = reference.count
        let a = reference.p, b = warped[0].p
        var count = 0.0, sa = 0.0, sb = 0.0
        for i in 0..<n where mask == nil || mask!.p[i] > 0.5 {
            count += 1
            sa += Double(a[i])
            sb += Double(b[i])
        }
        guard count > 16 else { return -1 }
        let ma = sa / count, mb = sb / count
        var saa = 0.0, sbb = 0.0, sab = 0.0
        for i in 0..<n where mask == nil || mask!.p[i] > 0.5 {
            let da = Double(a[i]) - ma, db = Double(b[i]) - mb
            saa += da * da
            sbb += db * db
            sab += da * db
        }
        guard saa > 1e-12, sbb > 1e-12 else { return -1 }
        return sab / (saa * sbb).squareRoot()
    }
}
