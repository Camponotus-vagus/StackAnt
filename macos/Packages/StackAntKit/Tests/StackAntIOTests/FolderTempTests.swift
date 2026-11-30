import Foundation
import Testing
@testable import StackAntIO

@Suite struct FolderLoaderTests {
    @Test func listsAndSortsNaturally() throws {
        let d = try TestSupport.scratchDir("folder")
        defer { try? FileManager.default.removeItem(at: d) }
        for n in ["img10.jpg", "img2.JPG", "img1.tif", "._img3.jpg", ".hidden.png", "notes.txt", "Img11.png", "a.bmp", "x.tiff", "y.jpeg"] {
            FileManager.default.createFile(atPath: d.appendingPathComponent(n).path, contents: Data())
        }
        try FileManager.default.createDirectory(at: d.appendingPathComponent("sub.jpg"), withIntermediateDirectories: false)
        let names = FolderLoader.listImages(in: d).map(\.lastPathComponent)
        #expect(names == ["a.bmp", "img1.tif", "img2.JPG", "img10.jpg", "Img11.png", "x.tiff", "y.jpeg"])
    }

    @Test func missingFolderIsEmpty() {
        #expect(FolderLoader.listImages(in: URL(fileURLWithPath: "/nonexistent/zzz")).isEmpty)
    }

    @Test func leadingZerosTieBreakByName() {
        #expect(FolderLoader.naturalLess("f01.jpg", "f1.jpg"))
        #expect(FolderLoader.naturalLess("f1.jpg", "f2.jpg"))
        #expect(FolderLoader.naturalLess("9.jpg", "a.jpg"))
    }
}

@Suite struct TempWorkspaceTests {
    @Test func makeRemoveCleanup() throws {
        let root = try TestSupport.scratchDir("tmpws")
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = TempWorkspace(root: root)
        let a = try ws.makeDirectory()
        let b = try ws.makeDirectory()
        #expect(a.lastPathComponent.hasPrefix("stackant_"))
        #expect(FileManager.default.fileExists(atPath: a.path))
        ws.remove(a)
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(ws.trackedDirectories.count == 1)
        ws.cleanupAll()
        #expect(!FileManager.default.fileExists(atPath: b.path))
        #expect(ws.trackedDirectories.isEmpty)
    }

    @Test func sweepStaleRespectsAgeTrackingAndSymlinks() throws {
        let root = try TestSupport.scratchDir("sweep")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let old = Date().addingTimeInterval(-48 * 3600)
        func mk(_ name: String, age: Date? = nil) throws -> URL {
            let u = root.appendingPathComponent(name)
            try fm.createDirectory(at: u, withIntermediateDirectories: true)
            if let age { try fm.setAttributes([.modificationDate: age], ofItemAtPath: u.path) }
            return u
        }
        let stale = try mk("stackant_stale", age: old)
        let fresh = try mk("stackant_fresh")
        let other = try mk("other_old", age: old)
        let target = try mk("target_old", age: old)
        try fm.createSymbolicLink(at: root.appendingPathComponent("stackant_link"), withDestinationURL: target)

        let ws = TempWorkspace(root: root)
        let tracked = try ws.makeDirectory()
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: tracked.path)

        #expect(ws.sweepStale(maxAgeHours: 24) == 1)
        #expect(!fm.fileExists(atPath: stale.path))
        for u in [fresh, other, target, tracked] { #expect(fm.fileExists(atPath: u.path)) }
        #expect(fm.fileExists(atPath: target.path))
        ws.cleanupAll()
    }
}
