import Foundation
import ImageIO

/// Lists image files of a folder (used when the user picks a folder instead of a video).
public enum FolderLoader {
    public static let extensions: Set<String> = ["tif", "tiff", "jpg", "jpeg", "png", "bmp"]

    /// Sorted naturally (frame2 before frame10), dot-files skipped (AppleDouble "._IMG.jpg" sidecars).
    public static func listImages(in folder: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        else { return [] }
        let kept = names.filter { name in
            guard !name.hasPrefix("."), extensions.contains((name as NSString).pathExtension.lowercased()) else { return false }
            var d: ObjCBool = false
            // fileExists follows symlinks, like Path.is_file().
            return FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path, isDirectory: &d) && !d.boolValue
        }
        return kept.sorted(by: naturalLess).map { folder.appendingPathComponent($0) }
    }

    public static func imageSize(of url: URL) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (w, h)
    }

    // MARK: natural ordering

    private enum Token: Equatable {
        case number(String)   // digits without leading zeros
        case text(String)     // case-folded
    }

    private static func tokens(_ name: String) -> [Token] {
        var out: [Token] = []
        var digits = ""
        var text = ""
        func flushDigits() {
            guard !digits.isEmpty else { return }
            let trimmed = String(digits.drop(while: { $0 == "0" }))
            out.append(.number(trimmed))
            digits = ""
        }
        func flushText() {
            guard !text.isEmpty else { return }
            out.append(.text(text.lowercased()))
            text = ""
        }
        for ch in name {
            if ch.isASCII, ch.isNumber {
                flushText(); digits.append(ch)
            } else {
                flushDigits(); text.append(ch)
            }
        }
        flushDigits(); flushText()
        return out
    }

    private static func less(_ a: Token, _ b: Token) -> Bool? {
        switch (a, b) {
        case let (.number(x), .number(y)):
            if x.count != y.count { return x.count < y.count }
            return x == y ? nil : x < y
        case (.number, .text): return true   // numbers sort before text, like the Python key
        case (.text, .number): return false
        case let (.text(x), .text(y)): return x == y ? nil : x < y
        }
    }

    static func naturalLess(_ a: String, _ b: String) -> Bool {
        let ta = tokens(a), tb = tokens(b)
        for (x, y) in zip(ta, tb) {
            if let r = less(x, y) { return r }
        }
        if ta.count != tb.count { return ta.count < tb.count }
        return a < b
    }
}
