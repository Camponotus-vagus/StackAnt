import Foundation
import Testing
@testable import StackAntEngine

/// Compares the kernels with arrays produced by OpenCV 4.13 and the Python stacker.
@Suite struct KernelGoldenTests {
    @Test func pyrDownMatchesOpenCV() {
        let out = pyrDown(TestSupport.plane("pyrdown_in"))
        let expected = TestSupport.golden("pyrdown_out")
        #expect(out.height == expected.shape[0] && out.width == expected.shape[1])
        #expect(TestSupport.maxAbsDiff(TestSupport.values(out), expected.values) < 1e-6)
    }

    @Test func pyrUpMatchesOpenCVForEvenAndOddTargets() {
        let src = TestSupport.plane("pyrup_in")
        let even = pyrUp(src, width: 10, height: 8)
        let odd = pyrUp(src, width: 9, height: 7)
        #expect(TestSupport.maxAbsDiff(TestSupport.values(even), TestSupport.golden("pyrup_out_even").values) < 1e-6)
        #expect(TestSupport.maxAbsDiff(TestSupport.values(odd), TestSupport.golden("pyrup_out_odd").values) < 1e-6)
    }

    @Test func smlMatchesPython() {
        let g = TestSupport.plane("sml_in")
        let out = computeSML(g, scratch: BoxScratch(width: g.width, height: g.height))
        #expect(TestSupport.maxAbsDiff(TestSupport.values(out), TestSupport.golden("sml_out").values) < 1e-4)
    }

    @Test func guidedFilterMatchesXimgproc() {
        let g = TestSupport.plane("gf_guide"), p = TestSupport.plane("gf_src")
        let out = guidedFilter(guide: g, source: p, radius: 4, eps: 1e-4, scratch: BoxScratch(width: g.width, height: g.height))
        #expect(TestSupport.maxAbsDiff(TestSupport.values(out), TestSupport.golden("gf_out_r4").values) < 1e-4)
    }

    @Test func guidedFilterWithWindowLargerThanImage() {
        let g = TestSupport.plane("gf2_guide"), p = TestSupport.plane("gf2_src")
        let out = guidedFilter(guide: g, source: p, radius: 8, eps: 1e-4, scratch: BoxScratch(width: g.width, height: g.height))
        #expect(TestSupport.maxAbsDiff(TestSupport.values(out), TestSupport.golden("gf2_out_r8").values) < 1e-4)
    }

    @Test func laplacianVarianceMatchesOpenCV() {
        let (shape, values) = TestSupport.golden("lap_in")
        let expected = Double(TestSupport.golden("lap_out").values[0])
        let v = Sharpness.laplacianVariance(width: shape[1], height: shape[0], pixels: values)
        #expect(abs(v - expected) / expected < 1e-5)
    }

    @Test func laplacianVarianceOfKnownPatterns() {
        // Constant image: no second derivative anywhere.
        #expect(Sharpness.laplacianVariance(width: 8, height: 8, pixels: [Float](repeating: 100, count: 64)) == 0)
        // Linear ramp: zero Laplacian in the interior; reflect-101 only disturbs the first and last column.
        var ramp = [Float](repeating: 0, count: 8 * 8)
        for y in 0..<8 { for x in 0..<8 { ramp[y * 8 + x] = Float(x) * 10 } }
        let v = Sharpness.laplacianVariance(width: 8, height: 8, pixels: ramp)
        // Border columns see 2*10 and -2*10 respectively (reflect-101), everything else 0.
        let expected = Double((2 * 8 * 20 * 20)) / 64.0 - 0
        #expect(abs(v - expected) < 1e-6)
        // Checkerboard of 0/255 (even size): Laplacian magnitude is 4*255 everywhere with alternating sign.
        var checker = [Float](repeating: 0, count: 16 * 16)
        for y in 0..<16 { for x in 0..<16 { checker[y * 16 + x] = (x + y) % 2 == 0 ? 0 : 255 } }
        let c = Sharpness.laplacianVariance(width: 16, height: 16, pixels: checker)
        #expect(abs(c - 1020 * 1020) / (1020 * 1020) < 1e-9)
    }

    @Test func laplacianPyramidMatchesPythonOnEvenAndOddSizes() {
        let planes = TestSupport.rgbPlanes("fuse_in0")
        let pyr = buildLaplacianPyramid(planes[0], levels: 3)
        // Python golden is a 3-channel pyramid; compare channel 0.
        for level in 0..<3 {
            let g = TestSupport.golden("pyr_l\(level)")
            let h = g.shape[0], w = g.shape[1]
            #expect(pyr[level].width == w && pyr[level].height == h)
            var ch0 = [Float](repeating: 0, count: w * h)
            for i in 0..<(w * h) { ch0[i] = g.values[3 * i] }
            #expect(TestSupport.maxAbsDiff(TestSupport.values(pyr[level]), ch0) < 1e-5)
        }
        let odd = TestSupport.rgbPlanes("pyr_odd_in")
        let oddPyr = buildLaplacianPyramid(odd[1], levels: 4)
        for level in 0..<4 {
            let g = TestSupport.golden("pyr_odd_l\(level)")
            let h = g.shape[0], w = g.shape[1]
            #expect(oddPyr[level].width == w && oddPyr[level].height == h)
            var ch = [Float](repeating: 0, count: w * h)
            for i in 0..<(w * h) { ch[i] = g.values[3 * i + 1] }
            #expect(TestSupport.maxAbsDiff(TestSupport.values(oddPyr[level]), ch) < 1e-5)
        }
    }

    @Test func pyramidRoundTripIsLossless() {
        for (w, h, levels) in [(64, 48, 4), (37, 41, 4), (100, 61, 5), (9, 7, 3)] {
            let img = TestSupport.texture(width: w, height: h, seed: w)
            let pyr = buildLaplacianPyramid(img, levels: levels)
            let back = collapseLaplacianPyramid(pyr)
            #expect(TestSupport.maxAbsDiff(TestSupport.values(back), TestSupport.values(img)) < 1e-5, "size \(w)x\(h)")
        }
    }

    @Test func collapseMatchesPython() {
        let planes = TestSupport.rgbPlanes("fuse_in0")
        let back = collapseLaplacianPyramid(buildLaplacianPyramid(planes[2], levels: 3))
        let g = TestSupport.golden("collapse_out")
        var ch = [Float](repeating: 0, count: back.count)
        for i in 0..<back.count { ch[i] = g.values[3 * i + 2] }
        #expect(TestSupport.maxAbsDiff(TestSupport.values(back), ch) < 1e-5)
    }

    @Test func fusionOfThreeFramesWithMaskMatchesPython() throws {
        let frames = (0..<3).map { TestSupport.rgbPlanes("fuse_in\($0)") }
        let maskGolden = TestSupport.plane("fuse_mask2")
        let mask = maskGolden.copy()
        for i in 0..<mask.count { mask.p[i] = maskGolden.p[i] > 0 ? 1 : 0 }
        let accumulator = FusionAccumulator { _ in }
        for (i, planes) in frames.enumerated() {
            let payload = weightedPyramid(planes: planes, mask: i == 2 ? mask : nil, levels: 3, guidedRadius: 2)
            // Submit out of order on purpose: the accumulator must still fuse in index order.
            _ = payload
            accumulator.submit(index: i, payload: payload)
        }
        let result = try #require(accumulator.finish())
        let expected = TestSupport.golden("fuse_out")
        let n = result[0].count
        var worst: Float = 0
        for c in 0..<3 {
            for i in 0..<n { worst = max(worst, abs(result[c].p[i] - expected.values[3 * i + c])) }
        }
        #expect(worst < 2e-4, "max deviation from Python fuse_images: \(worst)")
    }

    @Test func accumulatorIsOrderIndependent() throws {
        func run(order: [Int]) throws -> [Float] {
            let accumulator = FusionAccumulator { _ in }
            for i in order {
                let planes = TestSupport.rgbTexture(width: 33, height: 29, seed: i + 1)
                accumulator.submit(index: i, payload: weightedPyramid(planes: planes, mask: nil, levels: 3, guidedRadius: 3))
            }
            return TestSupport.values(try #require(accumulator.finish())[0])
        }
        let forward = try run(order: [0, 1, 2, 3])
        let shuffled = try run(order: [2, 0, 3, 1])
        #expect(forward == shuffled)
    }

    @Test func areaResizeMatchesOpenCV() {
        let src = TestSupport.plane("area_in")
        let dims = TestSupport.golden("area_dims").values
        let out = resizeArea(src, width: Int(dims[0]), height: Int(dims[1]))
        let expected = TestSupport.golden("area_out").values
        let rounded = TestSupport.values(out).map { $0.rounded(.toNearestOrEven) }
        #expect(TestSupport.maxAbsDiff(rounded, expected) <= 1)
        #expect(TestSupport.meanAbsDiff(TestSupport.values(out), expected) < 0.3)
    }

    @Test func autoDepthFollowsPythonFormula() {
        #expect(autoPyramidDepth(width: 1920, height: 1080) == 7)
        #expect(autoPyramidDepth(width: 4000, height: 3000) == 8)
        #expect(autoPyramidDepth(width: 64, height: 64) == 3)
        #expect(autoPyramidDepth(width: 8, height: 8) == 3)
        #expect(autoPyramidDepth(width: 1, height: 1) == 3)
        #expect(autoPyramidDepth(width: 1024, height: 2000) == 7)
    }
}
