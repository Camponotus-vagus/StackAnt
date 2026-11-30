import Foundation
import StackAntCore
import Testing
@testable import StackAntEngine

@Suite struct PyramidStackerTests {
    private final class LogBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ level: LogLevel, _ text: String) { lock.lock(); lines.append("\(level.rawValue): \(text)"); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    /// Frame whose left half comes from `sharp` and right half from `soft` (or the other way round).
    private func splitFrame(sharp: [Plane], soft: [Plane], sharpOnLeft: Bool) -> [Plane] {
        (0..<3).map { c in
            let out = sharp[c].copy()
            let w = out.width
            for y in 0..<out.height {
                for x in 0..<w {
                    let useSharp = (x < w / 2) == sharpOnLeft
                    out.p[y * w + x] = (useSharp ? sharp[c] : soft[c]).p[y * w + x]
                }
            }
            return out
        }
    }

    @Test func fuseTakesTheSharpHalfOfEachFrame() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 256, h = 192
        let sharp = TestSupport.rgbTexture(width: w, height: h, seed: 21)
        let soft = sharp.map { TestSupport.blurred($0, radius: 3) }
        let a = dir.appendingPathComponent("a.tif"), b = dir.appendingPathComponent("b.tif")
        try TestSupport.writeFrame(splitFrame(sharp: sharp, soft: soft, sharpOnLeft: true), to: a)
        try TestSupport.writeFrame(splitFrame(sharp: sharp, soft: soft, sharpOnLeft: false), to: b)
        let out = dir.appendingPathComponent("out.tif")

        let log = LogBuffer()
        let progressValues = Box<[Double]>([])
        let size = try await PyramidStacker.stack(
            frameURLs: [a, b], params: PyramidParams(align: false), outputURL: out,
            progress: { p in progressValues.value.append(p.fraction) }, log: log.add)
        #expect(size.width == w && size.height == h)

        let (result, sixteen) = try ImageFile.loadWithDepth(out)
        #expect(sixteen)
        let planes = Plane.planes(from: result)
        for c in 0..<3 {
            // Away from the seam each half should match the sharp texture far better than the soft one.
            let fusedLeft = TestSupport.meanAbsError(planes[c], sharp[c], xRange: 8..<(w / 2 - 16), yRange: 8..<(h - 8))
            let fusedRight = TestSupport.meanAbsError(planes[c], sharp[c], xRange: (w / 2 + 16)..<(w - 8), yRange: 8..<(h - 8))
            let softRight = TestSupport.meanAbsError(soft[c], sharp[c], xRange: (w / 2 + 16)..<(w - 8), yRange: 8..<(h - 8))
            #expect(fusedLeft < 0.005, "channel \(c) left error \(fusedLeft)")
            #expect(fusedRight < 0.005, "channel \(c) right error \(fusedRight)")
            #expect(fusedRight < softRight * 0.25, "fused \(fusedRight) vs soft \(softRight)")
        }
        let values = progressValues.value
        #expect(values.first == 0 && values.last == 1)
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 + 1e-12 })
        #expect(log.all.contains { $0.contains("2 frames") })
    }

    @Test func alignedStackRecoversShiftedFrames() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 640, h = 480
        let sharp = TestSupport.rgbTexture(width: w, height: h, seed: 31)
        let soft = sharp.map { TestSupport.blurred($0, radius: 3) }
        // Frame i is the scene moved by i-dependent shifts and a small scale change; the middle frame is the reference.
        let shifts: [(Double, Double, Double)] = [(6.5, -4.0, 1.012), (0, 0, 1.0), (-5.0, 3.5, 0.99)]
        var urls: [URL] = []
        for (i, s) in shifts.enumerated() {
            let cx = Double(w - 1) / 2, cy = Double(h - 1) / 2
            // reference -> frame mapping: scale about the centre then shift
            let g = Mat3([s.2, 0, cx - s.2 * cx + s.0, 0, s.2, cy - s.2 * cy + s.1, 0, 0, 1])
            let inverse = g.inverted()!
            let source = (0..<3).map { c in splitFrame(sharp: sharp, soft: soft, sharpOnLeft: i != 1)[c] }
            let warped = warpInverse(planes: source, matrix: inverse, width: w, height: h).planes
            let url = dir.appendingPathComponent("f\(i).tif")
            try TestSupport.writeFrame(warped, to: url)
            urls.append(url)
        }
        let out = dir.appendingPathComponent("out.tif")
        let log = LogBuffer()
        _ = try await PyramidStacker.stack(frameURLs: urls, params: PyramidParams(), outputURL: out,
                                           progress: { _ in }, log: log.add)
        let result = Plane.planes(from: try ImageFile.load(out))
        // Reference frame (middle) is sharp on the right; frames 0 and 2 are sharp on the left. After alignment
        // the left half should be as sharp as the source, which is only possible when the shifts were undone.
        let leftError = TestSupport.meanAbsError(result[0], sharp[0], xRange: 40..<(w / 2 - 20), yRange: 40..<(h - 40))
        let leftSoftError = TestSupport.meanAbsError(soft[0], sharp[0], xRange: 40..<(w / 2 - 20), yRange: 40..<(h - 40))
        #expect(leftError < leftSoftError * 0.5, "aligned left error \(leftError) vs soft \(leftSoftError)")
        #expect(log.all.contains { $0.contains("2 homography") || $0.contains("homography") }, "log: \(log.all)")
        #expect(!log.all.contains { $0.hasPrefix("warning") }, "log: \(log.all)")
    }

    @Test func unrelatedFramesAreDroppedAndAllFailingIsAnError() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 480, h = 360
        func frame(seed: Int, name: String, blur: Int = 0) throws -> URL {
            var planes = TestSupport.rgbTexture(width: w, height: h, seed: seed)
            if blur > 0 { planes = planes.map { TestSupport.blurred($0, radius: blur) } }
            let url = dir.appendingPathComponent(name)
            try TestSupport.writeFrame(planes, to: url)
            return url
        }
        let a = try frame(seed: 1, name: "a.tif"), a2 = try frame(seed: 1, name: "a2.tif", blur: 2)
        let stranger = try frame(seed: 77, name: "x.tif"), stranger2 = try frame(seed: 78, name: "y.tif")
        let log = LogBuffer()
        let out = dir.appendingPathComponent("o.tif")
        // Middle frame (index 1) is the reference; one unrelated frame is dropped, the related one is kept.
        _ = try await PyramidStacker.stack(frameURLs: [stranger, a, a2], params: PyramidParams(), outputURL: out,
                                           progress: { _ in }, log: log.add)
        #expect(log.all.contains { $0.hasPrefix("warning") && $0.contains("Dropped x.tif") }, "log: \(log.all)")
        #expect(FileManager.default.fileExists(atPath: out.path))

        let failing = dir.appendingPathComponent("fail.tif")
        do {
            _ = try await PyramidStacker.stack(frameURLs: [stranger, a, stranger2], params: PyramidParams(), outputURL: failing,
                                               progress: { _ in }, log: { _, _ in })
            Issue.record("expected failure when every frame fails alignment")
        } catch let error as StackAntError {
            guard case .stackingFailed = error else { Issue.record("unexpected error \(error)"); return }
        }
        #expect(!FileManager.default.fileExists(atPath: failing.path))
    }

    @Test func singleFrameIsReproduced() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let planes = TestSupport.rgbTexture(width: 97, height: 61, seed: 41)
        let url = dir.appendingPathComponent("one.tif")
        try TestSupport.writeFrame(planes, to: url)
        let out = dir.appendingPathComponent("o.tif")
        _ = try await PyramidStacker.stack(frameURLs: [url], params: PyramidParams(), outputURL: out, progress: { _ in }, log: { _, _ in })
        let result = Plane.planes(from: try ImageFile.load(out))
        for c in 0..<3 {
            #expect(TestSupport.maxAbsDiff(TestSupport.values(result[c]), TestSupport.values(planes[c])) < 3.0 / 65535)
        }
    }

    @Test func depthOverrideAndTinyImagesWork() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (w, h, depth) in [(5, 3, nil as Int?), (33, 17, 1), (33, 17, 2), (64, 64, 6)] {
            var urls: [URL] = []
            for i in 0..<3 {
                let url = dir.appendingPathComponent("t\(w)x\(h)_\(i).tif")
                try TestSupport.writeFrame(TestSupport.rgbTexture(width: w, height: h, seed: 50 + i), to: url)
                urls.append(url)
            }
            let out = dir.appendingPathComponent("o\(w)x\(h)_\(depth ?? 0).tif")
            let size = try await PyramidStacker.stack(frameURLs: urls, params: PyramidParams(depth: depth, align: false),
                                                      outputURL: out, progress: { _ in }, log: { _, _ in })
            #expect(size.width == w && size.height == h)
            let loaded = try ImageFile.load(out)
            #expect(loaded.pixels.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
        }
    }

    @Test func mismatchedSizesAndUnreadableFramesFail() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a.tif"), b = dir.appendingPathComponent("b.tif"), c = dir.appendingPathComponent("c.tif")
        try TestSupport.writeFrame(TestSupport.rgbTexture(width: 64, height: 48, seed: 1), to: a)
        try TestSupport.writeFrame(TestSupport.rgbTexture(width: 60, height: 48, seed: 2), to: b)
        try Data("junk".utf8).write(to: c)
        let out = dir.appendingPathComponent("o.tif")
        await #expect(throws: StackAntError.self) {
            _ = try await PyramidStacker.stack(frameURLs: [a, b, a], params: PyramidParams(align: false), outputURL: out,
                                               progress: { _ in }, log: { _, _ in })
        }
        await #expect(throws: StackAntError.self) {
            _ = try await PyramidStacker.stack(frameURLs: [a, c, a], params: PyramidParams(align: false), outputURL: out,
                                               progress: { _ in }, log: { _, _ in })
        }
        await #expect(throws: StackAntError.self) {
            _ = try await PyramidStacker.stack(frameURLs: [], params: PyramidParams(), outputURL: out,
                                               progress: { _ in }, log: { _, _ in })
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    @Test func cancellationStopsTheRunWithoutOutput() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for i in 0..<24 {
            let url = dir.appendingPathComponent("f\(i).tif")
            try TestSupport.writeFrame(TestSupport.rgbTexture(width: 320, height: 240, seed: 70 + i % 3), to: url)
            urls.append(url)
        }
        let out = dir.appendingPathComponent("o.tif")
        let started = Box<Bool>(false)
        let frames = urls
        let task = Task {
            try await PyramidStacker.stack(frameURLs: frames, params: PyramidParams(align: false), outputURL: out,
                                           progress: { _ in started.value = true }, log: { _, _ in })
        }
        while !started.value { try await Task.sleep(for: .milliseconds(2)) }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected the run to be cancelled")
        } catch let error as StackAntError {
            guard case .cancelled = error else { Issue.record("unexpected error \(error)"); return }
        }
        #expect(!FileManager.default.fileExists(atPath: out.path))
    }

    @Test func resultIsDeterministicAcrossRuns() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for i in 0..<9 {
            let url = dir.appendingPathComponent("f\(i).tif")
            let base = TestSupport.rgbTexture(width: 128, height: 96, seed: 80)
            try TestSupport.writeFrame(i % 2 == 0 ? base : base.map { TestSupport.blurred($0, radius: 1 + i % 3) }, to: url)
            urls.append(url)
        }
        var outputs: [Data] = []
        for run in 0..<2 {
            let out = dir.appendingPathComponent("o\(run).tif")
            _ = try await PyramidStacker.stack(frameURLs: urls, params: PyramidParams(align: false), outputURL: out,
                                               progress: { _ in }, log: { _, _ in })
            outputs.append(try Data(contentsOf: out))
        }
        #expect(outputs[0] == outputs[1])
    }

    @Test func slowFrameKeepsParkedFramesBoundedAndOutputUnchanged() async throws {
        let dir = try TestSupport.tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for i in 0..<24 {
            let url = dir.appendingPathComponent("f\(i).tif")
            let base = TestSupport.rgbTexture(width: 96, height: 64, seed: 90)
            try TestSupport.writeFrame(i % 2 == 0 ? base : base.map { TestSupport.blurred($0, radius: 1 + i % 3) }, to: url)
            urls.append(url)
        }
        let schedule = StackSchedule(workers: 3, outstanding: 5)
        let started = LogBuffer()
        let slowIndex = 1
        let slow = dir.appendingPathComponent("slow.tif")
        let run = try await PyramidStacker.stack(
            frameURLs: urls, params: PyramidParams(align: false), outputURL: slow, schedule: schedule,
            beforeFrame: { index in
                started.add(.info, "\(index)")
                if index == slowIndex { try? await Task.sleep(for: .milliseconds(400)) }
            },
            progress: { _ in }, log: { _, _ in })
        #expect(run.peakOutstanding <= schedule.outstanding, "outstanding \(run.peakOutstanding)")
        #expect(run.peakParked <= schedule.outstanding - 1, "parked \(run.peakParked)")
        // The other workers kept going while frame 1 was stuck (parallelism kept), up to the cap.
        #expect(run.peakParked >= 3, "parked \(run.peakParked)")
        #expect(started.all.count == urls.count)

        let plain = dir.appendingPathComponent("plain.tif")
        _ = try await PyramidStacker.stack(frameURLs: urls, params: PyramidParams(align: false), outputURL: plain,
                                           progress: { _ in }, log: { _, _ in })
        #expect(try Data(contentsOf: slow) == Data(contentsOf: plain))
    }

    @Test func scheduleKeepsPeakMemoryInsideTheBudget() {
        let gib: UInt64 = 1 << 30
        for (pixels, cores, memory) in [(3840 * 2160, 10, 32 * gib), (1920 * 1080, 10, 32 * gib),
                                         (3840 * 2160, 10, 8 * gib), (8000 * 6000, 4, 16 * gib),
                                         (640 * 480, 2, 8 * gib)] {
            let s = PyramidStacker.schedule(pixels: pixels, cores: cores, physicalMemory: memory)
            let budget = min(Double(memory) / 8, 4.0 * Double(gib))
            let peak = Double(pixels) * (Double(s.workers) * PyramidStacker.inFlightBytesPerPixel
                + Double(s.outstanding - s.workers) * PyramidStacker.parkedBytesPerPixel)
            #expect(s.workers >= 1 && s.outstanding >= s.workers && s.outstanding <= 2 * s.workers)
            if s.workers > 1 { #expect(peak <= budget, "\(pixels) px: \(s) peaks at \(peak / 1e6) MB") }
        }
        #expect(PyramidStacker.schedule(pixels: 1920 * 1080, cores: 10, physicalMemory: 32 * gib)
            == StackSchedule(workers: 9, outstanding: 18))
    }
}
