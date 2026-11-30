import Foundation
import Testing
import StackAntCore
import StackAntIO
@testable import StackAntPipeline

final class EventLog: Sendable {
    private let box = LockedBox<[BatchEvent]>([])
    func add(_ e: BatchEvent) { box.mutate { $0.append(e) } }
    var events: [BatchEvent] { box.value }

    var finished: (done: Int, failed: Int, skipped: Int, cancelled: Int)? {
        for case .finished(let d, let f, let s, let c) in events { return (d, f, s, c) }
        return nil
    }

    func lastItem(_ name: String) -> BatchItem? {
        var found: BatchItem?
        for case .itemUpdated(let item) in events where item.videoPath.hasSuffix("/" + name) { found = item }
        return found
    }
}

@Suite struct BatchControllerTests {
    static let settings = BatchSettings(
        method: .pyramid, pyramidParams: PyramidParams(align: false), export: ExportOptions(tiff: true, jpeg: true))

    func makeFolder() async throws -> URL {
        let dir = try TestSupport.scratchDir("batch")
        try await TestSupport.makeVideo(at: dir.appendingPathComponent("a.mp4"), frames: 8)
        try await TestSupport.makeVideo(at: dir.appendingPathComponent("b.mp4"), frames: 8)
        try Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }).write(to: dir.appendingPathComponent("broken.mp4"))
        try Data("sidecar".utf8).write(to: dir.appendingPathComponent("._a.mp4"))
        return dir
    }

    @Test func discoverAndTargets() async throws {
        let dir = try await makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let videos = BatchController.discoverVideos(in: dir)
        #expect(videos.map(\.lastPathComponent) == ["a.mp4", "b.mp4", "broken.mp4"])
        let targets = BatchController.outputTargets(for: videos[0], export: ExportOptions(tiff: true, jpeg: false))
        #expect(targets.map(\.lastPathComponent) == ["a_stacked.tif"])
    }

    @Test func isolatesFailureSkipsExistingAndWritesOnlyMissing() async throws {
        let dir = try await makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let videos = BatchController.discoverVideos(in: dir)

        let first = EventLog()
        await BatchController(videos: videos, settings: Self.settings).run { first.add($0) }
        let f = try #require(first.finished)
        #expect(f.done == 2 && f.failed == 1 && f.skipped == 0 && f.cancelled == 0)
        #expect(first.lastItem("a.mp4")?.status == .done)
        #expect(first.lastItem("b.mp4")?.status == .done)
        let broken = try #require(first.lastItem("broken.mp4"))
        #expect(broken.status == .failed)
        #expect(!broken.message.isEmpty && !broken.message.contains("\n"))
        for name in ["a_stacked.tif", "a_stacked.jpg", "b_stacked.tif", "b_stacked.jpg"] {
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), "\(name)")
        }
        #expect(first.lastItem("a.mp4")?.outputPaths.count == 2)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("broken_stacked.tif").path))

        // Second run: finished videos are skipped, the broken one fails again.
        let second = EventLog()
        await BatchController(videos: videos, settings: Self.settings).run { second.add($0) }
        let s = try #require(second.finished)
        #expect(s.done == 0 && s.failed == 1 && s.skipped == 2)
        #expect(second.lastItem("a.mp4")?.status == .skipped)

        // Partial outputs: only the missing JPEG is written, the TIFF is left alone.
        let jpg = dir.appendingPathComponent("b_stacked.jpg")
        let tif = dir.appendingPathComponent("b_stacked.tif")
        try FileManager.default.removeItem(at: jpg)
        let tifStamp = try FileManager.default.attributesOfItem(atPath: tif.path)[.modificationDate] as? Date
        let third = EventLog()
        await BatchController(videos: [videos[1]], settings: Self.settings).run { third.add($0) }
        #expect(third.lastItem("b.mp4")?.status == .done)
        #expect(third.lastItem("b.mp4")?.outputPaths.map { URL(fileURLWithPath: $0).lastPathComponent } == ["b_stacked.jpg"])
        #expect(FileManager.default.fileExists(atPath: jpg.path))
        #expect(try FileManager.default.attributesOfItem(atPath: tif.path)[.modificationDate] as? Date == tifStamp)

        // --no-skip equivalent: everything is processed again.
        let fourth = EventLog()
        await BatchController(videos: [videos[0]], settings: Self.settings, skipExisting: false).run { fourth.add($0) }
        #expect(fourth.lastItem("a.mp4")?.status == .done)
        #expect(fourth.lastItem("a.mp4")?.outputPaths.isEmpty == true) // outputs exist and are never overwritten
    }

    @Test func cancellationMarksCurrentAndRemaining() async throws {
        let dir = try await makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let videos = BatchController.discoverVideos(in: dir)
        let log = EventLog()
        let handle = LockedBox<Task<Void, Never>?>(nil)
        let controller = BatchController(videos: videos, settings: Self.settings)
        let task = Task {
            await controller.run { event in
                log.add(event)
                if case .itemUpdated(let item) = event, item.status == .running { handle.value?.cancel() }
            }
        }
        handle.mutate { $0 = task }
        await task.value
        let f = try #require(log.finished)
        #expect(f.done == 0 && f.failed == 0 && f.skipped == 0 && f.cancelled == 3)
        #expect(log.lastItem("a.mp4")?.message == "cancelled")
        #expect(log.lastItem("b.mp4")?.status == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("a_stacked.tif").path))
    }
}
