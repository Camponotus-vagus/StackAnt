import Darwin
import Dispatch
import Foundation
import StackAntPipeline

private let usage = """
usage:
  stackant-cli stack <video|folder> [--method pyramid|focus-stack|auto] [--every N] [--cap N]
                                    [--out DIR] [--no-tiff] [--no-jpeg]
  stackant-cli batch <folder>       [--method pyramid|focus-stack|auto] [--every N] [--cap N]
                                    [--no-tiff] [--no-jpeg] [--no-skip]

  --method   stacking backend (default: auto)
  --every N  keep every Nth video frame at extraction (default: 1)
  --cap N    keep at most N frames after sharpness filtering (default: per-video suggestion)
  --out DIR  output folder for `stack` (default: next to the video, or beside the image folder)
  --no-skip  `batch` only: re-process videos whose outputs already exist
Progress and log lines go to stderr, output paths to stdout. Exit status is non-zero on failure.
"""

struct Options {
    var command = ""
    var input = ""
    var method: StackMethod = .auto
    var every = 1
    var cap: Int?
    var out: String?
    var export = ExportOptions()
    var skipExisting = true
}

struct UsageError: Error { let message: String }

func parse(_ args: [String]) throws -> Options {
    var o = Options()
    var rest = args[...]
    guard let command = rest.popFirst(), command == "stack" || command == "batch" else {
        throw UsageError(message: "expected `stack` or `batch`")
    }
    o.command = command
    func value(_ flag: String) throws -> String {
        guard let v = rest.popFirst() else { throw UsageError(message: "\(flag) needs a value") }
        return v
    }
    func positive(_ flag: String) throws -> Int {
        guard let n = Int(try value(flag)), n > 0 else { throw UsageError(message: "\(flag) needs a positive integer") }
        return n
    }
    var positional: [String] = []
    while let arg = rest.popFirst() {
        switch arg {
        case "--method":
            guard let m = StackMethod(rawValue: try value(arg)) else {
                throw UsageError(message: "--method must be pyramid, focus-stack or auto")
            }
            o.method = m
        case "--every": o.every = try positive(arg)
        case "--cap": o.cap = try positive(arg)
        case "--out":
            guard command == "stack" else { throw UsageError(message: "--out is not supported by `batch` (outputs go next to each video)") }
            o.out = try value(arg)
        case "--no-tiff": o.export.tiff = false
        case "--no-jpeg": o.export.jpeg = false
        case "--no-skip":
            guard command == "batch" else { throw UsageError(message: "--no-skip only applies to `batch`") }
            o.skipExisting = false
        case "-h", "--help": throw UsageError(message: "")
        default:
            if arg.hasPrefix("--") { throw UsageError(message: "unknown option \(arg)") }
            positional.append(arg)
        }
    }
    guard positional.count == 1 else { throw UsageError(message: "expected exactly one input path") }
    o.input = positional[0]
    guard o.export.tiff || o.export.jpeg else { throw UsageError(message: "nothing to export: both --no-tiff and --no-jpeg given") }
    return o
}

func err(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

func out(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

let logSink: LogSink = { level, message in
    switch level {
    case .info: err(message)
    case .warning: err("warning: \(message)")
    case .error: err("error: \(message)")
    }
}

/// Prints a progress line when the stage label changes or every 10%.
final class ProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var lastLabel = ""
    private var lastBucket = -1

    func handler(prefix: String) -> @Sendable (StageProgress) -> Void {
        { [self] p in
            let bucket = Int(p.fraction * 10)
            lock.lock()
            let print = p.label != lastLabel || bucket != lastBucket
            lastLabel = p.label
            lastBucket = bucket
            lock.unlock()
            if print { err("[\(prefix)] \(p.label) \(Int((p.fraction * 100).rounded()))%") }
        }
    }
}

func seconds(_ d: Duration) -> String {
    let c = d.components
    return String(format: "%.2fs", Double(c.seconds) + Double(c.attoseconds) / 1e18)
}

func runStack(_ o: Options) async throws {
    let inputURL = URL(fileURLWithPath: (o.input as NSString).expandingTildeInPath).standardizedFileURL
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: inputURL.path, isDirectory: &isDir) else {
        throw UsageError(message: "\(o.input) does not exist")
    }
    let source: InputSource = isDir.boolValue ? .folder(inputURL) : .video(inputURL)
    let outDir = o.out.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
        ?? inputURL.deletingLastPathComponent()
    let baseName = (isDir.boolValue ? inputURL.lastPathComponent : inputURL.deletingPathExtension().lastPathComponent) + "_stacked"

    let runner = PipelineRunner(log: logSink)
    defer { runner.cleanup() }
    let printer = ProgressPrinter()
    let clock = ContinuousClock()
    let total = clock.now

    var t = clock.now
    let loaded = try await runner.load(source, extractDecimation: o.every, progress: printer.handler(prefix: "load"))
    err("[time] load \(seconds(clock.now - t)): \(loaded.frameURLs.count) frames, \(loaded.width)x\(loaded.height)")

    t = clock.now
    let scores = try await runner.score(loaded, progress: printer.handler(prefix: "score"))
    err("[time] score \(seconds(clock.now - t))")

    let filtered = runner.filter(scores, cap: o.cap)
    guard !filtered.keptIndices.isEmpty else { throw StackAntError.stackingFailed("no frames kept after filtering") }
    err("[filter] kept \(filtered.keptIndices.count) of \(scores.count) frames, unreadable \(filtered.unreadable), threshold \(String(format: "%.2f", filtered.threshold)), suggested cap \(filtered.suggestedCap)")
    let kept = filtered.keptIndices.map { loaded.frameURLs[$0] }

    t = clock.now
    let result = try await runner.stack(
        kept, method: o.method, pyramid: PyramidParams(), focus: FocusStackParams(),
        progress: printer.handler(prefix: "stack"))
    err("[time] stack \(seconds(clock.now - t)): \(result.method.rawValue), \(result.width)x\(result.height)")

    t = clock.now
    let written = try runner.export(result, baseName: baseName, directory: outDir, options: o.export)
    err("[time] export \(seconds(clock.now - t)); total \(seconds(clock.now - total))")
    for url in written { out(url.path) }
}

func runBatch(_ o: Options) async throws {
    let folder = URL(fileURLWithPath: (o.input as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    let videos = BatchController.discoverVideos(in: folder)
    guard !videos.isEmpty else { throw UsageError(message: "no videos found in \(o.input)") }
    err("[batch] \(videos.count) video(s) in \(folder.lastPathComponent)")
    let settings = BatchSettings(method: o.method, extractDecimation: o.every, cap: o.cap, export: o.export)
    let controller = BatchController(videos: videos, settings: settings, skipExisting: o.skipExisting)
    let clock = ContinuousClock()
    let started = clock.now
    let summary = SummaryBox()
    let lastLine = SummaryBox()
    let starts = ItemClock()
    await controller.run { event in
        switch event {
        case .log(let level, let message): logSink(level, message)
        case .itemUpdated(let item):
            let name = URL(fileURLWithPath: item.videoPath).lastPathComponent
            var line = "[\(item.status.rawValue)] \(name) \(item.step) \(item.message)"
            if item.status == .running { starts.markIfNeeded(item.videoPath) }
            if [.done, .failed, .cancelled].contains(item.status) { line += " (\(seconds(starts.elapsed(item.videoPath))))" }
            if lastLine.swap(line + "|" + name) != line + "|" + name { err(line) }
            if item.status == .done { for p in item.outputPaths { out(p) } }
        case .finished(let done, let failed, let skipped, let cancelled):
            summary.set((done, failed, skipped, cancelled))
        }
    }
    let r = summary.value
    err("[batch] finished in \(seconds(clock.now - started)): \(r.0) done, \(r.1) failed, \(r.2) skipped, \(r.3) cancelled")
    if r.1 > 0 || r.3 > 0 { throw ExitFailure() }
}

struct ExitFailure: Error {}

/// Wall-clock time per batch item, from its first `running` update.
final class ItemClock: @unchecked Sendable {
    private let lock = NSLock()
    private var starts: [String: ContinuousClock.Instant] = [:]
    func markIfNeeded(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        if starts[key] == nil { starts[key] = .now }
    }
    func elapsed(_ key: String) -> Duration {
        lock.lock(); defer { lock.unlock() }
        return starts[key].map { ContinuousClock.now - $0 } ?? .zero
    }
}

final class SummaryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (Int, Int, Int, Int) = (0, 0, 0, 0)
    private var text = ""
    var value: (Int, Int, Int, Int) { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ v: (Int, Int, Int, Int)) { lock.lock(); stored = v; lock.unlock() }
    func swap(_ s: String) -> String { lock.lock(); defer { lock.unlock() }; let old = text; text = s; return old }
}

@main
struct StackAntCLI {
    static func main() async {
        let options: Options
        do { options = try parse(Array(CommandLine.arguments.dropFirst())) } catch let e as UsageError {
            if !e.message.isEmpty { err("stackant-cli: \(e.message)\n") }
            err(usage)
            exit(e.message.isEmpty ? 0 : 2)
        } catch { exit(2) }

        let work = Task {
            switch options.command {
            case "stack": try await runStack(options)
            default: try await runBatch(options)
            }
        }
        // Ctrl-C cancels the running task so temp folders are removed before exit.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { err("[cli] interrupted, cancelling"); work.cancel() }
        interrupt.resume()

        do {
            try await work.value
        } catch let e as UsageError {
            err("stackant-cli: \(e.message)")
            exit(2)
        } catch is ExitFailure {
            exit(1)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            err("error: \(message)")
            var cancelled = error is CancellationError
            if case StackAntError.cancelled = error { cancelled = true }
            exit(cancelled ? 130 : 1)
        }
    }
}
