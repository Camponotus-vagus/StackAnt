import Foundation
import StackAntCore

/// Video discovery and output naming for batch runs. Pure file-system queries, no I/O writes.
public enum BatchNaming {
    /// Lowercased extensions without the leading dot.
    public static let videoExtensions: Set<String> = ["mp4", "mov", "avi", "mkv", "m4v", "mts", "m2ts"]

    /// Video files directly inside `folder` (non-recursive), sorted by full path code points.
    /// Returns an empty list when the folder is missing or cannot be listed.
    public static func discoverVideos(in folder: URL, fileManager: FileManager = .default) -> [URL] {
        guard isDirectory(folder, fileManager: fileManager),
              let entries = try? fileManager.contentsOfDirectory(
                  at: folder, includingPropertiesForKeys: nil, options: []
              )
        else { return [] }
        return entries
            .filter { isVideo($0, fileManager: fileManager) }
            .sorted { $0.path(percentEncoded: false).unicodeScalars.lexicographicallyPrecedes($1.path(percentEncoded: false).unicodeScalars) }
    }

    /// Destination files next to the source video for the selected formats.
    ///
    /// When a sibling video shares the stem (`clip.mp4` and `clip.mov`), the source extension is
    /// kept in the name so the outputs neither overwrite nor skip each other.
    public static func outputTargets(
        for video: URL,
        export: ExportOptions,
        fileManager: FileManager = .default
    ) -> [URL] {
        let stem = video.deletingPathExtension().lastPathComponent
        let base: String
        if sharesStemWithSibling(video, fileManager: fileManager) {
            base = "\(stem)_\(video.pathExtension)_stacked"
        } else {
            base = "\(stem)_stacked"
        }
        let folder = video.deletingLastPathComponent()
        var targets: [URL] = []
        if export.tiff {
            targets.append(folder.appending(component: "\(base).tif"))
        }
        if export.jpeg {
            targets.append(folder.appending(component: "\(base).jpg"))
        }
        return targets
    }

    /// True only when at least one output is selected and every selected output already exists.
    public static func isAlreadyDone(
        video: URL,
        export: ExportOptions,
        fileManager: FileManager = .default
    ) -> Bool {
        let targets = outputTargets(for: video, export: export, fileManager: fileManager)
        return !targets.isEmpty && targets.allSatisfy { fileManager.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    // MARK: - Private

    /// Dot-files are excluded: macOS writes `._clip.mp4` AppleDouble sidecars with the video
    /// extension on exFAT and SD cards, and those are not videos.
    private static func isVideo(_ url: URL, fileManager: FileManager) -> Bool {
        guard !url.lastPathComponent.hasPrefix("."),
              videoExtensions.contains(url.pathExtension.lowercased())
        else { return false }
        var isDir = ObjCBool(false)
        return fileManager.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir) && !isDir.boolValue
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir = ObjCBool(false)
        return fileManager.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDir) && isDir.boolValue
    }

    private static func sharesStemWithSibling(_ video: URL, fileManager: FileManager) -> Bool {
        guard let siblings = try? fileManager.contentsOfDirectory(
            at: video.deletingLastPathComponent(), includingPropertiesForKeys: nil, options: []
        ) else { return false }
        let stem = video.deletingPathExtension().lastPathComponent.lowercased()
        let name = video.lastPathComponent
        return siblings.contains { sibling in
            sibling.deletingPathExtension().lastPathComponent.lowercased() == stem
                && sibling.lastPathComponent != name
                && isVideo(sibling, fileManager: fileManager)
        }
    }
}
