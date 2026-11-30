import Darwin
import Foundation
import StackAntCore
import Testing
@testable import StackAntEngine

/// Opt-in benchmark on real frames. Run in release mode:
///   STACKANT_BENCH_DIR=/path/to/frames [STACKANT_BENCH_FRAMES=40] [STACKANT_BENCH_OUT=/path/out.tif] \
///   swift test -c release -Xswiftc -enable-testing --filter BenchmarkTests
@Suite struct BenchmarkTests {
    static let directory = ProcessInfo.processInfo.environment["STACKANT_BENCH_DIR"]

    private static func peakRSSMegabytes() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_maxrss) / 1_048_576
    }

    private static func frames() throws -> [URL] {
        let dir = try #require(directory)
        return try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasSuffix(".tif") }.sorted()
            .map { URL(fileURLWithPath: dir).appendingPathComponent($0) }
    }

    @Test(.enabled(if: directory != nil)) func scoreAndStackRealFrames() async throws {
        let all = try Self.frames()
        let want = Int(ProcessInfo.processInfo.environment["STACKANT_BENCH_FRAMES"] ?? "") ?? 40
        let count = min(want, all.count)
        let picked = (0..<count).map { all[$0 * all.count / count] }

        let t0 = ContinuousClock.now
        let scores = try await Sharpness.score(urls: all) { _ in }
        let scoreTime = ContinuousClock.now - t0
        print("BENCH score \(all.count) frames: \(scoreTime) (unreadable: \(scores.filter { $0.score == nil }.count))")

        let outDir = ProcessInfo.processInfo.environment["STACKANT_BENCH_OUT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("stackant-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        for align in [false, true] {
            let out = outDir.appendingPathComponent(align ? "stack-aligned.tif" : "stack-unaligned.tif")
            let logs = Box<[String]>([])
            let rssBefore = Self.peakRSSMegabytes()
            let start = ContinuousClock.now
            let size = try await PyramidStacker.stack(
                frameURLs: picked, params: PyramidParams(align: align), outputURL: out,
                progress: { _ in }, log: { level, text in logs.value.append("\(level.rawValue): \(text)") })
            let elapsed = ContinuousClock.now - start
            print("BENCH stack \(count) frames \(size.width)x\(size.height) align=\(align): \(elapsed), peak RSS \(Int(Self.peakRSSMegabytes())) MB (before \(Int(rssBefore)) MB)")
            for line in logs.value { print("BENCH   \(line)") }
        }
        print("BENCH output in \(outDir.path)")
    }
}
