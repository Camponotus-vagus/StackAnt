import Foundation

/// Pure command building and probe parsing for ffmpeg/ffprobe (port of frame_extractor.py).
public enum FFmpegCommand {
    public static let framePattern = "frame_%05d.tif"

    /// ffmpeg arguments without the program name. The output pattern is relative: run ffmpeg with
    /// the output folder as its working directory so a '%' in the folder name cannot corrupt it.
    /// `startNumber` defaults to 1 (frame_00001.tif), matching the AVFoundation backend.
    public static func arguments(
        video: String, decimation: Int = 1, startSeconds: Double? = nil, endSeconds: Double? = nil,
        startNumber: Int = 1
    ) -> [String] {
        var args = ["-hide_banner", "-y"]
        if let s = startSeconds, s != 0 { args += ["-ss", "\(s)"] }
        if let e = endSeconds, e != 0 { args += ["-to", "\(e)"] }
        args += ["-i", video]
        if decimation > 1 { args += ["-vf", "select='not(mod(n\\,\(decimation)))'"] }
        // rgb24 matters: ffmpeg's TIFF encoder otherwise keeps yuv420p (YCbCr TIFF), which ImageIO cannot read.
        args += ["-fps_mode", "vfr", "-pix_fmt", "rgb24", "-start_number", "\(startNumber)", framePattern]
        return args
    }

    /// ffprobe arguments reading container/stream headers only (no packet scan).
    public static func probeArguments(_ path: String) -> [String] {
        ["-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=nb_frames,duration,avg_frame_rate:format=duration",
         "-of", "json", "-i", path]
    }

    /// Frame count from `probeArguments` output; prefers nb_frames, falls back to duration x rate.
    public static func parseFrameCount(probeJSON: String) -> Int? {
        guard let data = probeJSON.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let stream = (root["streams"] as? [[String: Any]])?.first ?? [:]
        let format = root["format"] as? [String: Any] ?? [:]
        if let nb = positive(stream["nb_frames"]) { return Int(nb) }
        guard let duration = positive(stream["duration"]) ?? positive(format["duration"]),
              let rate = parseRate(stream["avg_frame_rate"])
        else { return nil }
        return max(1, Int((duration * rate).rounded()))
    }

    /// Latest "frame=  123" value in an ffmpeg progress line.
    public static func progressFrame(in line: String) -> Int? {
        guard let r = line.range(of: #"frame=\s*(\d+)"#, options: .regularExpression) else { return nil }
        // take the last occurrence in the line
        var last: Int?
        var search = line.startIndex..<line.endIndex
        while let m = line.range(of: #"frame=\s*(\d+)"#, options: .regularExpression, range: search) {
            last = Int(line[m].drop(while: { !$0.isNumber }))
            search = m.upperBound..<line.endIndex
        }
        _ = r
        return last
    }

    /// Why ffmpeg could not open its input ("Invalid data found when processing input"), or nil
    /// when the log shows a different kind of failure.
    public static func openFailureReason(in log: String) -> String? {
        for line in log.split(whereSeparator: \.isNewline).reversed() {
            for marker in ["Error opening input: ", "Error opening input file: "] {
                guard let r = line.range(of: marker) else { continue }
                let reason = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if !reason.isEmpty { return reason.prefix(1).lowercased() + reason.dropFirst() }
            }
        }
        if log.contains("does not contain any stream") || log.contains("matches no streams") { return "no video stream" }
        return nil
    }

    private static func positive(_ value: Any?) -> Double? {
        let d: Double?
        switch value {
        case let s as String: d = Double(s)
        case let n as NSNumber: d = n.doubleValue
        default: d = nil
        }
        guard let d, d > 0, d.isFinite else { return nil }
        return d
    }

    private static func parseRate(_ value: Any?) -> Double? {
        guard let s = value as? String else { return nil }
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        guard let n = positive(String(parts[0])) else { return nil }
        let d = parts.count > 1 ? positive(String(parts[1])) : 1
        guard let d else { return nil }
        return n / d
    }
}
