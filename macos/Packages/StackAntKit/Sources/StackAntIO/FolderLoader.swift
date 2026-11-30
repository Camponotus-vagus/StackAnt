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
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int,
           let h = props[kCGImagePropertyPixelHeight] as? Int {
            return (w, h)
        }
        // ImageIO reports no pixel size for compressed YCbCr TIFFs (what ffmpeg writes for the
        // Python app), although the engine decodes them; read the size from the first IFD.
        return tiffSize(of: url)
    }

    static func tiffSize(of url: URL) -> (width: Int, height: Int)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        func read(_ offset: UInt64, _ count: Int) -> [UInt8]? {
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.read(upToCount: count), data.count == count else { return nil }
            return [UInt8](data)
        }
        guard let header = read(0, 8) else { return nil }
        let little: Bool
        switch (header[0], header[1]) {
        case (0x49, 0x49): little = true
        case (0x4D, 0x4D): little = false
        default: return nil
        }
        func u16(_ b: [UInt8], _ i: Int) -> Int {
            little ? Int(b[i]) | Int(b[i + 1]) << 8 : Int(b[i]) << 8 | Int(b[i + 1])
        }
        func u32(_ b: [UInt8], _ i: Int) -> Int {
            little ? u16(b, i) | u16(b, i + 2) << 16 : u16(b, i) << 16 | u16(b, i + 2)
        }
        guard u16(header, 2) == 42 else { return nil }
        let ifd = UInt64(u32(header, 4))
        guard let countBytes = read(ifd, 2) else { return nil }
        let count = u16(countBytes, 0)
        guard count > 0, let entries = read(ifd + 2, count * 12) else { return nil }
        var width: Int?
        var height: Int?
        for e in 0..<count {
            let base = e * 12
            let tag = u16(entries, base)
            guard tag == 256 || tag == 257 else { continue }
            let value: Int
            switch u16(entries, base + 2) {
            case 3: value = u16(entries, base + 8)
            case 4: value = u32(entries, base + 8)
            default: continue
            }
            if tag == 256 { width = value } else { height = value }
        }
        guard let width, let height, width > 0, height > 0 else { return nil }
        return (width, height)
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
