import Foundation
import Testing
@testable import StackAntIO

/// Manual benchmark: STACKANT_REAL_VIDEO=/path/video.mp4 swift test -c release -Xswiftc -enable-testing --filter RealVideoTests
@Suite struct RealVideoTests {
    static let path = ProcessInfo.processInfo.environment["STACKANT_REAL_VIDEO"]

    @Test(.enabled(if: path != nil))
    func compareBackends() async throws {
        let video = URL(fileURLWithPath: try #require(Self.path))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("stackant_iobench_\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        var results: [ExtractionBackend: ExtractedFrames] = [:]
        for (label, pref) in [("avfoundation", ExtractionPreference.avFoundationOnly), ("ffmpeg", .ffmpegOnly)] {
            let out = root.appendingPathComponent("frames-\(label)")
            let t0 = ContinuousClock.now
            let r = try await VideoFrameExtractor().extract(video: video, into: out, preference: pref)
            let dt = ContinuousClock.now - t0
            let bytes = r.frameURLs.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0) }
            print("BENCH \(label): \(r.frameURLs.count) frames \(r.width)x\(r.height) \(bytes / 1_000_000) MB "
                + String(format: "(%.2f MB/frame)", Double(bytes) / Double(max(1, r.frameURLs.count)) / 1e6) + " in \(dt)")
            results[r.backend] = r
        }
        // ffmpeg may drop a few frames (-fps_mode vfr), so match each sample against nearby indices.
        let av = try #require(results[.avFoundation]).frameURLs, ff = try #require(results[.ffmpeg]).frameURLs
        for k in [0, av.count / 2, av.count - 10] where k >= 0 && k < av.count {
            var best: (mad: Double, bias: [Double], j: Int)?
            for j in max(0, k - 8)...min(ff.count - 1, k + 8) {
                let (mad, bias) = try ColourTests.difference(av[k], ff[j])
                if best == nil || mad < best!.mad { best = (mad, bias, j) }
            }
            if let best {
                print("COLOUR frame \(k + 1) vs ffmpeg \(best.j + 1): mad \(best.mad) bias \(best.bias)")
            }
        }
    }
}
