import Foundation
import StackAntCore
import Testing
@testable import StackAntLogic

@Suite("BatchNaming")
struct BatchNamingTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(component: "stackant-logic-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func touch(_ url: URL) throws {
        try Data("x".utf8).write(to: url)
    }

    private func names(_ urls: [URL]) -> [String] {
        urls.map(\.lastPathComponent)
    }

    @Test func discoverFiltersSortsAndIsNonRecursive() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["Vid_b.mp4", "Vid_a.mp4", "clip.MOV", "movie.mkv", "old.avi"] {
            try touch(dir.appending(component: name))
        }
        for name in ["still.tiff", "shot.jpg", "Vid_a.mp4.metadata", "notes.txt"] {
            try touch(dir.appending(component: name))
        }
        let sub = dir.appending(component: "subdir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try touch(sub.appending(component: "nested.mp4"))

        let found = BatchNaming.discoverVideos(in: dir)
        #expect(names(found) == ["Vid_a.mp4", "Vid_b.mp4", "clip.MOV", "movie.mkv", "old.avi"])
        #expect(found.allSatisfy { $0.path(percentEncoded: false).hasPrefix("/") })
        #expect(!found.contains { $0.path(percentEncoded: false).contains("nested") })
    }

    @Test func discoverSkipsDotFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try touch(dir.appending(component: "Vid.mp4"))
        try touch(dir.appending(component: "._Vid.mp4"))
        try touch(dir.appending(component: ".hidden.mov"))
        #expect(names(BatchNaming.discoverVideos(in: dir)) == ["Vid.mp4"])
    }

    @Test func discoverMissingFolderReturnsEmpty() {
        let missing = URL(fileURLWithPath: "/no/such/folder/stackant-logic")
        #expect(BatchNaming.discoverVideos(in: missing).isEmpty)
    }

    @Test func outputTargetsNextToSourceForSelectedFormats() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appending(component: "Vid_x.mp4")

        let both = BatchNaming.outputTargets(for: video, export: ExportOptions(tiff: true, jpeg: true))
        #expect(names(both) == ["Vid_x_stacked.tif", "Vid_x_stacked.jpg"])
        #expect(both.allSatisfy { $0.deletingLastPathComponent() == dir })

        let tiffOnly = BatchNaming.outputTargets(for: video, export: ExportOptions(tiff: true, jpeg: false))
        #expect(names(tiffOnly) == ["Vid_x_stacked.tif"])
    }

    @Test func outputTargetsDisambiguateVideosSharingAStem() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try touch(dir.appending(component: "clip.mp4"))
        try touch(dir.appending(component: "clip.mov"))
        try touch(dir.appending(component: "._clip.avi"))
        try touch(dir.appending(component: "solo.mp4"))
        let export = ExportOptions(tiff: true, jpeg: true)

        let mp4 = BatchNaming.outputTargets(for: dir.appending(component: "clip.mp4"), export: export)
        let mov = BatchNaming.outputTargets(for: dir.appending(component: "clip.mov"), export: export)
        let solo = BatchNaming.outputTargets(for: dir.appending(component: "solo.mp4"), export: export)
        #expect(names(mp4) == ["clip_mp4_stacked.tif", "clip_mp4_stacked.jpg"])
        #expect(names(mov) == ["clip_mov_stacked.tif", "clip_mov_stacked.jpg"])
        #expect(names(solo) == ["solo_stacked.tif", "solo_stacked.jpg"])
    }

    @Test func isAlreadyDoneRequiresAllSelectedTargets() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let video = dir.appending(component: "Vid_x.mp4")
        let export = ExportOptions(tiff: true, jpeg: true)

        #expect(!BatchNaming.isAlreadyDone(video: video, export: export))
        try touch(dir.appending(component: "Vid_x_stacked.tif"))
        #expect(!BatchNaming.isAlreadyDone(video: video, export: export))
        try touch(dir.appending(component: "Vid_x_stacked.jpg"))
        #expect(BatchNaming.isAlreadyDone(video: video, export: export))
    }

    @Test func isAlreadyDoneFalseWhenNoFormatsSelected() {
        let video = URL(fileURLWithPath: "/tmp/stackant-logic-none/Vid_x.mp4")
        #expect(!BatchNaming.isAlreadyDone(video: video, export: ExportOptions(tiff: false, jpeg: false)))
    }
}
