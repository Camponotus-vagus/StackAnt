import Foundation
import StackAntCore

/// Pure command-line building and log analysis for the focus-stack CLI
/// (port of stacker.py).
public enum FocusStackCommand {
    /// Marker prepended to a failure message when the OpenCL signature scrolled out of the tail.
    public static let openCLMarker = "[OpenCL kernel failure]"

    // focus-stack's GPU wavelet kernel fails on macOS' deprecated OpenCL with
    // "can't create cl_mem handle ...". A bare "OpenCL" also appears in harmless
    // device/banner lines, so only genuine error signatures count.
    private static let openCLFailure = try! NSRegularExpression(
        pattern: #"cl_mem|(?-i:\bCL_(?:OUT_OF_[A-Z_]+|INVALID_[A-Z_]+|[A-Z_]*FAILURE)\b)|opencl[^\n]{0,40}(?:error|exception|fail)|(?:error|exception|fail)[^\n]{0,40}opencl"#,
        options: [.caseInsensitive]
    )
    // "[ 40/214] Grayscale aligned_frame_00023.tif"
    private static let progressRegex = try! NSRegularExpression(pattern: #"\[\s*(\d+)\s*/\s*(\d+)\s*\]"#)

    public static func isOpenCLFailure(_ text: String) -> Bool {
        openCLFailure.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Retry exactly once, only for a genuine OpenCL failure, never in compare mode and never
    /// when OpenCL is already off.
    public static func shouldRetryWithoutOpenCL(
        log: String, compareMode: Bool, alreadyRetried: Bool, params: FocusStackParams, extraCLI: String
    ) -> Bool {
        if compareMode || alreadyRetried || params.noOpenCL || extraCLI.contains("--no-opencl") { return false }
        return isOpenCLFailure(log)
    }

    /// Fraction 0...1 from the last "[ N/M]" in a line, nil if absent.
    public static func progressFraction(in line: String) -> Double? {
        let range = NSRange(line.startIndex..., in: line)
        let matches = progressRegex.matches(in: line, range: range)
        guard let m = matches.last,
              let r1 = Range(m.range(at: 1), in: line), let r2 = Range(m.range(at: 2), in: line),
              let cur = Double(line[r1]), let total = Double(line[r2]), total > 0
        else { return nil }
        return min(1, cur / total)
    }

    /// CLI arguments without the program name. `--key=value` form, frames last.
    /// `sharpStrength` is intentionally not forwarded: focus-stack has no such option and warns on
    /// unknown flags (same as the Python app).
    public static func arguments(
        frames: [String],
        output: String,
        params: FocusStackParams = .init(),
        haloRadius: Int? = nil,
        extraCLI: String = ""
    ) throws -> [String] {
        var args = [
            "--output=\(output)",
            "--consistency=\(params.consistency)",
            "--denoise=\(params.denoise ? 1 : 0)",
        ]
        if let haloRadius { args.append("--halo-radius=\(haloRadius)") }
        let extra = try shellSplit(extraCLI)
        if params.noOpenCL, !extra.contains("--no-opencl") { args.append("--no-opencl") }
        args.append(contentsOf: extra)
        args.append(contentsOf: frames)
        return args
    }

    /// Bare file names plus their shared directory, keeping the command line short.
    /// Returns (nil, paths) unchanged when the frames do not share one directory.
    public static func splitCommonDirectory(_ frames: [URL]) -> (directory: URL?, names: [String]) {
        let absolute = frames.map { $0.standardizedFileURL }
        let dirs = Set(absolute.map { $0.deletingLastPathComponent().path })
        guard dirs.count == 1, let dir = dirs.first else { return (nil, frames.map(\.path)) }
        // "./" keeps a name starting with '-' from being read as an option.
        let names = absolute.map { $0.lastPathComponent.hasPrefix("-") ? "./" + $0.lastPathComponent : $0.lastPathComponent }
        return (URL(fileURLWithPath: dir, isDirectory: true), names)
    }

    /// POSIX-style word splitting (quotes and backslash escapes), like Python's shlex.split.
    public static func shellSplit(_ text: String) throws -> [String] {
        var words: [String] = []
        var current = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for ch in text {
            if escaped {
                // Inside double quotes a backslash only escapes " \ $ `.
                if quote == "\"", !"\"\\$`".contains(ch) { current.append("\\") }
                current.append(ch); escaped = false; inWord = true
                continue
            }
            if let q = quote {
                if ch == q { quote = nil }
                else if ch == "\\", q == "\"" { escaped = true }
                else { current.append(ch) }
                continue
            }
            switch ch {
            case "\\": escaped = true; inWord = true
            case "'", "\"": quote = ch; inWord = true
            case " ", "\t", "\n":
                if inWord { words.append(current); current = ""; inWord = false }
            default: current.append(ch); inWord = true
            }
        }
        if quote != nil || escaped { throw StackAntError.stackingFailed("Invalid extra focus-stack options: unbalanced quotes") }
        if inWord { words.append(current) }
        return words
    }

    public static func shellQuote(_ s: String) -> String {
        if !s.isEmpty, s.allSatisfy({ $0.isLetter || $0.isNumber || "@%+=:,./-_".contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}
