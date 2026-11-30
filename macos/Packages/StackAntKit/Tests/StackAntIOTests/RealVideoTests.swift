import Foundation
import Testing
@testable import StackAntIO

/// Manual benchmark: STACKANT_REAL_VIDEO=/path/video.mp4 swift test --filter RealVideoTests
@Suite struct RealVideoTests {
    static let path = ProcessInfo.processInfo.environment["STACKANT_REAL_VIDEO"]

    @Test(.enabled(if: path != nil))
    func compareBackends() async throws {
        let video = URL(fileURLWithPath: Self.path!)
        let root = URL(fileURLWithPath: "/private/tmp/stackant-io")
        for (label, pref) in [("avfoundation", ExtractionPreference.avFoundationOnly), ("ffmpeg", .ffmpegOnly)] {
            let out = root.appendingPathComponent("frames-\(label)")
            let t0 = ContinuousClock.now
            let r = try await VideoFrameExtractor().extract(video: video, into: out, preference: pref)
            let dt = ContinuousClock.now - t0
            let bytes = r.frameURLs.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? Int) ?? 0) }
            print("BENCH \(label): \(r.frameURLs.count) frames \(r.width)x\(r.height) \(bytes / 1_000_000) MB in \(dt)")
        }
    }
}
