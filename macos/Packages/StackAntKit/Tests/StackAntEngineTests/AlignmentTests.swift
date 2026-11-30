import CoreGraphics
import Foundation
import Testing
@testable import StackAntEngine

@Suite struct AlignmentTests {
    /// Rotation + scale about the image centre followed by a shift: maps reference -> moving.
    private func similarity(width: Int, height: Int, degrees: Double, scale: Double, shift: (Double, Double)) -> Mat3 {
        let cx = Double(width - 1) / 2, cy = Double(height - 1) / 2
        let a = degrees * .pi / 180
        let c = scale * cos(a), s = scale * sin(a)
        // p' = R(p - centre) + centre + shift
        let tx = cx - (c * cx - s * cy) + shift.0
        let ty = cy - (s * cx + c * cy) + shift.1
        return Mat3([c, -s, tx, s, c, ty, 0, 0, 1])
    }

    /// Frame `moving` such that moving(G p) == reference(p).
    private func makeMoving(_ reference: Plane, mapping g: Mat3, blur: Int = 1) -> Plane {
        let inverse = g.inverted()!
        let warped = warpInverse(planes: [reference], matrix: inverse, width: reference.width, height: reference.height).planes[0]
        return blur > 0 ? TestSupport.blurred(warped, radius: blur) : warped
    }

    private func maxError(_ estimate: Mat3, _ truth: Mat3, width: Int, height: Int) -> Double {
        var worst = 0.0
        for y in stride(from: 0, to: height, by: height / 8) {
            for x in stride(from: 0, to: width, by: width / 8) {
                let (a, b) = estimate.apply(x: Double(x), y: Double(y))
                let (c, d) = truth.apply(x: Double(x), y: Double(y))
                worst = max(worst, hypot(a - c, b - d))
            }
        }
        return worst
    }

    @Test func matrixAlgebra() {
        let m = Mat3([2, 0.5, 3, -0.3, 1.5, -2, 0.001, 0.002, 1])
        let id = m * m.inverted()!
        for (i, v) in id.m.enumerated() { #expect(abs(v - Mat3.identity.m[i]) < 1e-12) }
        let s = Mat3.scaling(fromWidth: 1000, height: 500, toWidth: 500, height: 250)
        let (x, y) = s.apply(x: 0, y: 0)
        #expect(abs(x + 0.25) < 1e-12 && abs(y + 0.25) < 1e-12)
    }

    @Test func plausibilityMirrorsPythonLimits() {
        #expect(linearPartIsPlausible(a: 1, b: 0, c: 0, d: 1))
        #expect(linearPartIsPlausible(a: 1.03, b: 0.01, c: -0.01, d: 1.03))
        #expect(!linearPartIsPlausible(a: 1.4, b: 0, c: 0, d: 1.4))     // scale
        #expect(!linearPartIsPlausible(a: 0.7, b: 0, c: 0, d: 0.7))
        #expect(!linearPartIsPlausible(a: 0.96, b: -0.28, c: 0.28, d: 0.96))   // ~16 degrees
        #expect(!linearPartIsPlausible(a: 1.3, b: 0, c: 0, d: 0.9))      // anisotropy
        #expect(!linearPartIsPlausible(a: -1, b: 0, c: 0, d: 1))          // reflection
        #expect(homographyIsPlausible(similarity(width: 1000, height: 800, degrees: 2, scale: 1.02, shift: (5, 3)), width: 1000, height: 800))
        let tilted = Mat3([1, 0, 0, 0, 1, 0, 3e-4, 0, 1])   // 30% scale change across 1000 px
        #expect(!homographyIsPlausible(tilted, width: 1000, height: 800))
        #expect(!homographyIsPlausible(Mat3([.nan, 0, 0, 0, 1, 0, 0, 0, 1]), width: 100, height: 100))
    }

    @Test func warpInverseSamplesWithReplicatedBordersAndMask() {
        let p = Plane(width: 8, height: 8, zero: true)
        for y in 0..<8 { for x in 0..<8 { p.p[y * 8 + x] = Float(x) } }
        let (out, mask) = warpInverse(planes: [p], matrix: .translation(2.5, 0), width: 8, height: 8)
        // dst(x) = src(x + 2.5): inside bilinear, beyond the right edge replicated, and masked as invalid.
        #expect(abs(out[0].p[0] - 2.5) < 1e-6)
        #expect(abs(out[0].p[7] - 7) < 1e-6)
        let m = try! #require(mask)
        #expect(m.p[0] == 1 && m.p[4] == 1)   // 4 + 2.5 = 6.5 rounds to 7 -> valid
        #expect(m.p[5] == 0 && m.p[7] == 0)   // 5 + 2.5 = 7.5 rounds to 8 -> outside
        let (_, noMask) = warpInverse(planes: [p], matrix: .identity, width: 8, height: 8)
        #expect(noMask == nil)
    }

    @Test func visionRecoversRotationScaleAndShift() async throws {
        let w = 1600, h = 1100
        let ref = TestSupport.texture(width: w, height: h, seed: 11)
        let truth = similarity(width: w, height: h, degrees: 1.0, scale: 1.02, shift: (9.5, -4.2))
        let moving = makeMoving(ref, mapping: truth)
        let reference = try #require(AlignmentReference(referenceGray: ref))
        let estimate = try #require(try await Alignment.estimate(reference: reference, movingGray: moving))
        #expect(estimate.kind == .homography)
        let err = maxError(estimate.matrix, truth, width: w, height: h)
        print("homography max error px:", err, "correlation", estimate.correlation)
        #expect(err < 0.6)
        #expect(estimate.correlation > 0.9)
    }

    @Test func visionRecoversPureTranslationSign() async throws {
        let w = 1000, h = 700
        let ref = TestSupport.texture(width: w, height: h, seed: 12)
        let truth = Mat3.translation(14, -9)
        let moving = makeMoving(ref, mapping: truth)
        let reference = try #require(AlignmentReference(referenceGray: ref))
        let estimate = try #require(try await Alignment.estimate(reference: reference, movingGray: moving))
        let err = maxError(estimate.matrix, truth, width: w, height: h)
        print("translation case: kind", estimate.kind, "max error px:", err)
        #expect(err < 0.5)
        // The translational request alone must follow the same sign convention.
        let down = AlignmentReference.makeGrayImage(moving)!
        let (tx, ty) = try #require(try await Alignment.translation(reference: reference.image, moving: down))
        #expect(abs(tx - 14) <= 1.5)
        #expect(abs(ty - 9) <= 1.5)   // lower-left origin flips y
    }

    @Test func identityFramesGiveIdentityWarp() async throws {
        let w = 900, h = 600
        let ref = TestSupport.texture(width: w, height: h, seed: 13)
        let reference = try #require(AlignmentReference(referenceGray: ref))
        let estimate = try #require(try await Alignment.estimate(reference: reference, movingGray: TestSupport.blurred(ref, radius: 1)))
        #expect(maxCornerDisplacement(estimate.matrix, width: w, height: h) < 0.5)
    }

    @Test func unrelatedFramesAreRejected() async throws {
        let w = 700, h = 500
        let ref = TestSupport.texture(width: w, height: h, seed: 14)
        let other = TestSupport.texture(width: w, height: h, seed: 99)
        let reference = try #require(AlignmentReference(referenceGray: ref))
        let estimate = try await Alignment.estimate(reference: reference, movingGray: other)
        #expect(estimate == nil, "estimate: \(String(describing: estimate))")
    }

    /// More concurrent registrations than the cooperative pool has threads: without the Vision gate
    /// every pool thread blocked inside Vision while its internal work waited for a pool thread: a hang.
    @Test(.timeLimit(.minutes(1))) func concurrentRegistrationsCompleteAndAgree() async throws {
        let w = 640, h = 480
        let ref = TestSupport.texture(width: w, height: h, seed: 13)
        let reference = try #require(AlignmentReference(referenceGray: ref))
        let moving = makeMoving(ref, mapping: similarity(width: w, height: h, degrees: 0.5, scale: 1.01, shift: (4, -3)))
        let serial = try #require(try await Alignment.estimate(reference: reference, movingGray: moving))
        let count = ProcessInfo.processInfo.activeProcessorCount * 3
        let results = try await withThrowingTaskGroup(of: AlignmentEstimate?.self) { group in
            for _ in 0..<count { group.addTask { try await Alignment.estimate(reference: reference, movingGray: moving) } }
            var all: [AlignmentEstimate?] = []
            for try await r in group { all.append(r) }
            return all
        }
        #expect(results.count == count)
        #expect(results.allSatisfy { $0?.matrix == serial.matrix && $0?.kind == serial.kind })
    }
}
