import CoreGraphics
import Foundation
import Testing
import StackAntCore
import StackAntEngine
@testable import StackAntPipeline

@Suite struct PipelineRunnerTests {
    static let quiet: LogSink = { _, _ in }

    @Test func filterDropsOutliersAndUnreadable() {
        let runner = PipelineRunner(log: Self.quiet)
        var scores = (0..<8).map { FrameScore(index: $0, path: "f\($0)", score: 100) }
        scores.append(FrameScore(index: 8, path: "f8", score: 1))
        scores.append(FrameScore(index: 9, path: "f9", score: nil))
        let r = runner.filter(scores)
        #expect(r.keptIndices == Array(0..<8))
        #expect(r.unreadable == 1)
        #expect(abs(r.threshold - 57.9) < 0.1)
        #expect(r.suggestedCap == 10)
    }

    @Test func filterAppliesSuggestedAndExplicitCap() {
        let runner = PipelineRunner(log: Self.quiet)
        let scores = (0..<150).map { FrameScore(index: $0, path: "f\($0)", score: 50) }
        let suggested = runner.filter(scores)
        #expect(suggested.suggestedCap == 75)
        #expect(suggested.keptIndices.count == 75)
        #expect(suggested.keptIndices.first == 0 && suggested.keptIndices.last == 149)
        #expect(runner.filter(scores, cap: 20).keptIndices.count == 20)
        #expect(runner.filter(scores, cap: 500).keptIndices.count == 150)
    }

    @Test func filterExplicitThreshold() {
        let runner = PipelineRunner(log: Self.quiet)
        let scores = [10.0, 20, 30, 40].enumerated().map { FrameScore(index: $0.offset, path: "f", score: $0.element) }
        #expect(runner.filter(scores, threshold: 25).keptIndices == [2, 3])
    }

    @Test func folderPipelineEndToEnd() async throws {
        let dir = try TestSupport.scratchDir("e2e")
        defer { try? FileManager.default.removeItem(at: dir) }
        let frames = dir.appendingPathComponent("frames")
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        try TestSupport.writeFocusFolder(frames, bands: 8, softFrames: 1)

        let runner = PipelineRunner(log: Self.quiet)
        defer { runner.cleanup() }
        let loaded = try await runner.load(.folder(frames), extractDecimation: 1) { _ in }
        #expect(loaded.frameURLs.count == 9)
        #expect(loaded.width == 128 && loaded.height == 96)

        let scores = try await runner.score(loaded) { _ in }
        #expect(scores.count == 9)
        #expect(scores.allSatisfy { $0.score != nil })

        let filtered = runner.filter(scores)
        #expect(!filtered.keptIndices.contains(8), "the fully blurred frame must be dropped")
        #expect(filtered.keptIndices.count >= 6)
        let kept = filtered.keptIndices.map { loaded.frameURLs[$0] }

        let result = try await runner.stack(kept, method: .auto, pyramid: PyramidParams(align: false), focus: FocusStackParams()) { _ in }
        #expect(result.method == .pyramid)
        #expect(result.width == 128 && result.height == 96)
        #expect(FileManager.default.fileExists(atPath: result.tiffURL.path))

        let stackedScore = try #require(Sharpness.laplacianVariance(url: result.tiffURL))
        let frameScores = scores.prefix(8).compactMap(\.score)
        let meanFrame = frameScores.reduce(0, +) / Double(frameScores.count)
        #expect(stackedScore > meanFrame, "stack \(stackedScore) vs mean frame \(meanFrame)")

        let preview = try runner.previewImage(of: result, maxPixels: 64)
        #expect(max(preview.width, preview.height) == 64)

        let out = dir.appendingPathComponent("out")
        let written = try runner.export(result, baseName: "e2e", directory: out, options: ExportOptions(tiff: true, jpeg: true))
        #expect(written.map(\.lastPathComponent) == ["e2e.tif", "e2e.jpg"])
        #expect(written.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        let (_, sixteen) = try ImageFile.loadWithDepth(written[0])
        #expect(sixteen)

        runner.cleanup()
        #expect(!FileManager.default.fileExists(atPath: result.tiffURL.path))
    }

    @Test func eightBitResultIsWidenedLosslessly() async throws {
        let dir = try TestSupport.scratchDir("widen")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("eight.tif")
        let source = TestSupport.texture(width: 32, height: 24)
        try ImageFile.save8BitTIFF(source, to: url)
        let before = try ImageFile.loadWithDepth(url)
        #expect(!before.sixteenBit)
        let size = try await PipelineRunner.ensure16Bit(url)
        #expect(size.width == 32 && size.height == 24)
        let after = try ImageFile.loadWithDepth(url)
        #expect(after.sixteenBit)
        #expect(zip(before.image.pixels, after.image.pixels).allSatisfy { abs($0 - $1) < 1e-4 })
    }

    @Test func loadRejectsEmptyFolderAndMissingVideo() async throws {
        let dir = try TestSupport.scratchDir("bad")
        defer { try? FileManager.default.removeItem(at: dir) }
        let runner = PipelineRunner(log: Self.quiet)
        await #expect(throws: StackAntError.self) { try await runner.load(.folder(dir), extractDecimation: 1) { _ in } }
        await #expect(throws: StackAntError.self) {
            try await runner.load(.video(dir.appendingPathComponent("nope.mp4")), extractDecimation: 1) { _ in }
        }
    }

    @Test func cancelledTaskThrowsCancelled() async throws {
        let dir = try TestSupport.scratchDir("cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        try TestSupport.writeFocusFolder(dir, bands: 4, softFrames: 0)
        let runner = PipelineRunner(log: Self.quiet)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await runner.stack(FolderLoaderShim.images(dir), method: .pyramid, pyramid: PyramidParams(),
                                          focus: FocusStackParams()) { _ in }
        }
        do {
            _ = try await task.value
            Issue.record("expected cancellation")
        } catch StackAntError.cancelled {
        }
    }

    @Test func videoLoadHonoursDecimation() async throws {
        let dir = try TestSupport.scratchDir("video")
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appendingPathComponent("clip.mp4")
        try await TestSupport.makeVideo(at: video, frames: 10)
        let runner = PipelineRunner(log: Self.quiet)
        defer { runner.cleanup() }
        let all = try await runner.load(.video(video), extractDecimation: 1) { _ in }
        #expect(all.frameURLs.count == 10)
        let half = try await runner.load(.video(video), extractDecimation: 2) { _ in }
        #expect(half.frameURLs.count == 5)
        #expect(half.width == 320 && half.height == 240)
    }
}

import StackAntIO
enum FolderLoaderShim {
    static func images(_ dir: URL) -> [URL] { FolderLoader.listImages(in: dir) }
}
