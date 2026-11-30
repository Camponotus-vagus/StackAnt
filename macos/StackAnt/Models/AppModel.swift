import AppKit
import AVFoundation
import Observation
import StackAntCore
import StackAntLogic
import StackAntPipeline
import SwiftUI

/// State and actions of one main window. All long work runs in a single
/// cancellable Task that calls the async pipeline API.
@MainActor @Observable
final class AppModel {
    // MARK: Types

    struct Activity: Equatable {
        var title: String
        var progress: StageProgress?
    }

    struct Status: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let isError: Bool
        var revealURLs: [URL] = []
    }

    enum Stage { case empty, awaitingExtraction, ready }
    enum ImporterKind { case video, folder, exportFolder }

    struct DisplayImage {
        let id: String
        let image: CGImage
        let isFullResolution: Bool
    }

    struct VideoInfo {
        var duration: Double?
        var pixelSize: CGSize?
    }

    // MARK: Collaborators

    let prefs = Preferences.shared
    let log = LogStore.shared
    let tools = ToolStatus.shared

    private var _runner: PipelineRunner?
    private var task: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var imageCache: [String: CGImage] = [:]
    fileprivate var isDemo = false

    // MARK: Input

    private(set) var input: InputSource?
    private(set) var videoInfo: VideoInfo?
    private(set) var posterImage: CGImage?
    private(set) var loaded: LoadedFrames?

    // MARK: Filter

    private(set) var scores: [FrameScore] = []
    var threshold: Double = 0
    private(set) var distribution = ScoreDistribution(values: [])
    var capEnabled = false
    var capValue = 75
    private(set) var suggestedCap = 0
    private(set) var keptMask: [Bool] = []
    private(set) var overrides: [Int: Bool] = [:]
    private(set) var unreadableCount = 0
    var selectedFrame: Int? {
        didSet { if selectedFrame != oldValue { refreshPreview() } }
    }

    // MARK: Results and preview

    private(set) var results: [StackMethod: StackResult] = [:]
    private(set) var shownMethod: StackMethod?
    var showInputFrame = false {
        didSet { if showInputFrame != oldValue { refreshPreview() } }
    }
    private(set) var display: DisplayImage?
    var zoom: Double = 1
    var actualSizeZoom: Double = 1

    // MARK: Export

    var exportName = ""
    var exportDirectory: URL?
    var pendingOverwrite: [String] = []

    // MARK: UI state

    private(set) var activity: Activity?
    private(set) var status: Status?
    var showInspector = true
    var showImporter = false
    var importerKind: ImporterKind = .video

    // MARK: Derived

    var stage: Stage {
        if loaded != nil { return .ready }
        return input == nil ? .empty : .awaitingExtraction
    }

    var isBusy: Bool { activity != nil }

    var inputName: String? {
        switch input {
        case .video(let url), .folder(let url): url.lastPathComponent
        case nil: nil
        }
    }

    var isVideoInput: Bool {
        if case .video = input { return true }
        return false
    }

    var keptCount: Int { keptMask.reduce(0) { $0 + ($1 ? 1 : 0) } }

    var keptURLs: [URL] {
        zip(scores, keptMask).compactMap { score, kept in
            kept ? URL(fileURLWithPath: score.path) : nil
        }
    }

    var shownResult: StackResult? { shownMethod.flatMap { results[$0] } }

    var canExport: Bool { shownResult != nil && !isBusy }

    var focusStackUsable: Bool { tools.focusStack != false }

    var title: String { inputName ?? AppInfo.name }

    var subtitle: String {
        guard stage == .ready else { return "" }
        return "\(keptCount) of \(scores.count) frames kept"
    }

    /// Full-resolution pixel size of whatever is on screen, for the "actual size" zoom.
    var fullPixelSize: CGSize {
        if showsFrame {
            return CGSize(width: loaded?.width ?? 0, height: loaded?.height ?? 0)
        }
        if let r = shownResult { return CGSize(width: r.width, height: r.height) }
        return videoInfo?.pixelSize ?? .zero
    }

    var showsFrame: Bool { loaded != nil && (showInputFrame || shownResult == nil) }

    // MARK: Runner

    private func runner() -> PipelineRunner {
        if let r = _runner { return r }
        let r = PipelineRunner(log: LogStore.sink)
        _runner = r
        return r
    }

    // MARK: Opening input

    func presentImporter(_ kind: ImporterKind) {
        guard !isBusy else { return }
        importerKind = kind
        showImporter = true
    }

    func open(_ urls: [URL]) {
        guard let url = urls.first, !isBusy else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            setStatus("\(url.lastPathComponent) no longer exists.", isError: true)
            return
        }
        if isDirectory.boolValue { openFolder(url) } else { openVideo(url) }
    }

    func openVideo(_ url: URL) {
        guard !isBusy else { return }
        resetForNewInput()
        input = .video(url)
        prefs.noteRecent(url)
        prefillExport(for: url)
        setStatus("Loaded \(url.lastPathComponent). Choose how many frames to keep, then extract.")
        Task {
            await tools.refreshIfNeeded()
            await loadVideoInfo(url)
        }
    }

    func openFolder(_ url: URL) {
        guard !isBusy else { return }
        resetForNewInput()
        input = .folder(url)
        prefs.noteRecent(url)
        prefillExport(for: url)
        Task { await tools.refreshIfNeeded() }
        startLoad()
    }

    func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            setStatus(error.localizedDescription, isError: true)
        case .success(let urls):
            guard let url = urls.first else { return }
            switch importerKind {
            case .video: openVideo(url)
            case .folder: openFolder(url)
            case .exportFolder: exportDirectory = url
            }
        }
    }

    private func resetForNewInput() {
        task?.cancel()
        previewTask?.cancel()
        _runner?.cleanup()
        _runner = nil
        ThumbnailCache.shared.removeAll()
        imageCache = [:]
        input = nil
        videoInfo = nil
        posterImage = nil
        loaded = nil
        scores = []
        keptMask = []
        overrides = [:]
        unreadableCount = 0
        distribution = ScoreDistribution(values: [])
        results = [:]
        shownMethod = nil
        showInputFrame = false
        display = nil
        selectedFrame = nil
        zoom = 1
        status = nil
        pendingOverwrite = []
    }

    private func loadVideoInfo(_ url: URL) async {
        let asset = AVURLAsset(url: url)
        var info = VideoInfo()
        if let duration = try? await asset.load(.duration), duration.isNumeric {
            info.duration = duration.seconds
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize) {
            info.pixelSize = size
        }
        guard case .video(let current) = input, current == url else { return }
        videoInfo = info

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 2400, height: 2400)
        let time = CMTime(seconds: (info.duration ?? 0) / 2, preferredTimescale: 600)
        if let image = try? await generator.image(at: time).image,
           case .video(let still) = input, still == url, loaded == nil {
            posterImage = image
            refreshPreview()
        }
    }

    // MARK: Extraction and scoring

    /// Extracts a video, or (re)loads a folder whose earlier load was cancelled or failed.
    func extract() {
        guard stage == .awaitingExtraction, !isBusy else { return }
        startLoad()
    }

    private func startLoad() {
        guard let source = input else { return }
        let decimation = prefs.settings.extractDecimation
        let title = isVideoInput ? "Extracting frames" : "Loading images"
        run(title, onFailure: { [self] in abandonLoad() }) { [self] in
            let runner = runner()
            let frames = try await runner.load(source, extractDecimation: decimation, progress: progressHandler())
            try Task.checkCancellation()
            loaded = frames
            update(title: "Scoring \(frames.frameURLs.count) frames")
            let scores = try await runner.score(frames, progress: progressHandler())
            try Task.checkCancellation()
            applyScores(scores, runner: runner)
        }
    }

    /// A load or scoring pass that did not finish leaves `loaded` without scores, a state
    /// from which neither Extract nor Stack is reachable. Go back to awaiting extraction and
    /// drop the partial frames (a 4K video can leave tens of GB in the temp folder).
    private func abandonLoad() {
        guard scores.isEmpty else { return }
        loaded = nil
        keptMask = []
        _runner?.cleanup()
        _runner = nil
        ThumbnailCache.shared.removeAll()
        imageCache = [:]
        refreshPreview()
    }

    private func applyScores(_ newScores: [FrameScore], runner: PipelineRunner) {
        scores = newScores
        overrides = [:]
        let initial = runner.filter(newScores, k: prefs.filterK)
        distribution = ScoreDistribution(newScores)
        threshold = distribution.clamp(initial.threshold)
        suggestedCap = initial.suggestedCap
        capEnabled = initial.suggestedCap < newScores.count
        capValue = max(1, initial.suggestedCap)
        unreadableCount = initial.unreadable
        if initial.unreadable > 0 {
            log.append(.warning, "\(initial.unreadable) frame(s) could not be read and were excluded.")
        }
        refilter()
        selectedFrame = keptMask.firstIndex(of: true) ?? 0
        setStatus("\(keptCount) of \(newScores.count) frames kept. Adjust the filter, then stack.")
        refreshPreview()
    }

    // MARK: Filtering

    /// Recomputes the kept mask from threshold + cap, then layers manual overrides on top.
    func refilter() {
        guard !scores.isEmpty else { return }
        #if DEBUG
        if isDemo { demoRefilter(); return }
        #endif
        // Manual choices share the cap with the auto-kept frames, as in the Python app.
        keptMask = FrameFilter.keptMask(
            for: scores, threshold: threshold, cap: capEnabled ? capValue : nil, overrides: overrides)
    }

    /// Slider position for the threshold, on the distribution's linear or log track.
    var thresholdPosition: Double {
        get { distribution.position(of: threshold) }
        set {
            threshold = distribution.value(at: newValue)
            refilter()
        }
    }

    func applyAutoThreshold() {
        guard !scores.isEmpty else { return }
        #if DEBUG
        if isDemo { demoRefilter(); return }
        #endif
        let result = runner().filter(scores, k: prefs.filterK, cap: scores.count)
        threshold = distribution.clamp(result.threshold)
        refilter()
    }

    func useSuggestedCap() {
        capValue = max(1, suggestedCap)
        capEnabled = true
        refilter()
    }

    func toggleFrame(_ index: Int) {
        guard keptMask.indices.contains(index), scores[index].score != nil else { return }
        overrides[index] = !keptMask[index]
        refilter()
    }

    func resetOverrides() {
        overrides = [:]
        refilter()
    }

    // MARK: Stacking

    func stack() {
        guard stage == .ready, !isBusy else { return }
        let urls = keptURLs
        guard !urls.isEmpty else {
            setStatus("No frames selected for stacking.", isError: true)
            return
        }
        let s = prefs.settings
        var method = s.method
        if method == .focusStack, !focusStackUsable {
            method = .pyramid
            log.append(.warning, "focus-stack is not installed; stacking with Pyramid instead.")
        }
        run("Stacking \(urls.count) frames") { [self] in
            let runner = runner()
            let result = try await runner.stack(
                urls, method: method, pyramid: s.pyramidParams, focus: s.focusParams,
                progress: progressHandler()
            )
            try Task.checkCancellation()
            adopt([result])
            setStatus("Stacked \(urls.count) frames with \(result.method.title) in \(Format.duration(result.elapsed)).")
        }
    }

    func compare() {
        guard stage == .ready, !isBusy, focusStackUsable else { return }
        let urls = keptURLs
        guard !urls.isEmpty else {
            setStatus("No frames selected for Compare.", isError: true)
            return
        }
        let s = prefs.settings
        run("Compare 1 of 2: Pyramid") { [self] in
            let runner = runner()
            var produced: [StackResult] = []
            var failures: [String] = []
            for (n, method) in [StackMethod.pyramid, .focusStack].enumerated() {
                update(title: "Compare \(n + 1) of 2: \(method.title)", progress: nil)
                do {
                    produced.append(try await runner.stack(
                        urls, method: method, pyramid: s.pyramidParams, focus: s.focusParams,
                        progress: progressHandler()
                    ))
                } catch {
                    if Self.isCancellation(error) { throw error }
                    log.append(.error, "\(method.title) failed: \(error.localizedDescription)")
                    failures.append(method.title)
                }
            }
            adopt(produced)
            switch (produced.count, failures.first) {
            case (2, _): setStatus("Compare complete. Use the switch below the image to inspect either result.")
            case (1, let failed?): setStatus("Compare: \(failed) failed, showing the other result. See the log.", isError: true)
            default: setStatus("Compare: both methods failed. See the log.", isError: true)
            }
        }
    }

    private func adopt(_ produced: [StackResult]) {
        guard !produced.isEmpty else { return }
        results = Dictionary(uniqueKeysWithValues: produced.map { ($0.method, $0) })
        shownMethod = results[.pyramid] != nil ? .pyramid : produced[0].method
        showInputFrame = false
        zoom = 1
        refreshPreview()
    }

    func showMethod(_ method: StackMethod) {
        guard results[method] != nil else { return }
        shownMethod = method
        showInputFrame = false
        refreshPreview()
    }

    // MARK: Export

    private func prefillExport(for url: URL) {
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        let stem = isDirectory.boolValue ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
        exportName = "\(stem.isEmpty ? "output" : stem)_stacked"
        if !prefs.exportToSourceFolder, !prefs.customExportFolder.isEmpty {
            exportDirectory = URL(fileURLWithPath: prefs.customExportFolder, isDirectory: true)
        } else {
            // Beside an image folder, not inside it (like the CLI): a result written into the folder
            // would be picked up as one more frame the next time the folder is opened.
            exportDirectory = url.deletingLastPathComponent()
        }
    }

    func export(overwrite: Bool = false) {
        guard let result = shownResult, !isBusy else {
            setStatus("Nothing to export. Stack a result first.", isError: true)
            return
        }
        let options = prefs.settings.export
        guard options.tiff || options.jpeg else {
            setStatus("Select at least one output format (TIFF or JPEG).", isError: true)
            return
        }
        guard let directory = exportDirectory else {
            setStatus("Choose an output folder first.", isError: true)
            return
        }
        let name = Self.sanitizedFileName(exportName)
        var targets: [URL] = []
        if options.tiff { targets.append(directory.appending(path: "\(name).tif")) }
        if options.jpeg { targets.append(directory.appending(path: "\(name).jpg")) }
        let existing = targets.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty, !overwrite {
            pendingOverwrite = existing.map(\.lastPathComponent)
            return
        }
        let reveal = prefs.revealAfterExport
        run("Exporting") { [self] in
            let runner = runner()
            let written = try await Task.detached(priority: .userInitiated) {
                try runner.export(result, baseName: name, directory: directory, options: options)
            }.value
            setStatus("Exported \(written.map(\.lastPathComponent).joined(separator: ", ")).", revealURLs: written)
            if reveal { NSWorkspace.shared.activateFileViewerSelecting(written) }
        }
    }

    static func sanitizedFileName(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacing(/[\/:\\]/, with: "_")
        return cleaned.isEmpty ? "output_stacked" : cleaned
    }

    // MARK: Preview

    /// Picks what the detail pane shows and loads it off the main thread.
    func refreshPreview(fullResolution: Bool = false) {
        previewTask?.cancel()
        #if DEBUG
        if isDemo { demoPreview(); return }
        #endif
        enum Target {
            case result(StackResult)
            case frame(URL)
        }
        let target: Target
        let key: String
        if loaded != nil {
            if !showsFrame, let result = shownResult {
                target = .result(result)
                key = "result-\(result.method.rawValue)"
            } else if let index = selectedFrame, scores.indices.contains(index) {
                let url = URL(fileURLWithPath: scores[index].path)
                target = .frame(url)
                key = "frame-\(url.path)"
            } else {
                display = nil
                return
            }
        } else if let poster = posterImage {
            display = DisplayImage(id: "poster", image: poster, isFullResolution: true)
            return
        } else {
            display = nil
            return
        }

        let cacheKey = "\(key)-\(fullResolution ? "full" : "fit")"
        if let cached = imageCache[cacheKey] {
            display = DisplayImage(id: key, image: cached, isFullResolution: fullResolution)
            return
        }
        if display?.id != key { display = nil }

        let fullEdge = Int(max(fullPixelSize.width, fullPixelSize.height))
        let maxPixels = fullResolution ? max(fullEdge, 1) : 3072
        let runner = runner()
        previewTask = Task { [weak self] in
            let image: CGImage?
            switch target {
            case .result(let result):
                image = await Task.detached(priority: .userInitiated) {
                    try? runner.previewImage(of: result, maxPixels: maxPixels)
                }.value
            case .frame(let url):
                image = await Task.detached(priority: .userInitiated) {
                    PipelineRunner.thumbnail(of: url, maxPixels: maxPixels)
                }.value
            }
            guard let self, !Task.isCancelled, let image else { return }
            if self.imageCache.count > 6 { self.imageCache.removeAll() }
            self.imageCache[cacheKey] = image
            self.display = DisplayImage(id: key, image: image, isFullResolution: fullResolution)
        }
    }

    /// What the preview shows, for VoiceOver and UI tests: derived from the image on screen,
    /// which can lag the selection while a new one loads.
    var previewDescription: String {
        guard let id = display?.id else { return "No preview" }
        if id == "poster" { return "Video still" }
        if let method = results.keys.first(where: { id == "result-\($0.rawValue)" }) {
            return "Stacked result, \(method.title)"
        }
        if let score = scores.first(where: { id == "frame-\($0.path)" }) {
            return "Input frame \(score.index + 1)"
        }
        return "Preview image"
    }

    func ensureFullResolution() {
        guard let display, !display.isFullResolution, loaded != nil else { return }
        refreshPreview(fullResolution: true)
    }

    func zoomIn() { setZoom(zoom * 1.25) }
    func zoomOut() { setZoom(zoom / 1.25) }
    func zoomToFit() { setZoom(1) }
    func zoomToActualSize() { setZoom(max(actualSizeZoom, 1)) }

    func setZoom(_ value: Double) {
        zoom = min(max(value, 1), 32)
        if zoom > 1.2 { ensureFullResolution() }
    }

    // MARK: Task plumbing

    func cancel() { task?.cancel() }

    func shutdown() {
        task?.cancel()
        previewTask?.cancel()
        _runner?.cleanup()
        _runner = nil
    }

    private func run(_ title: String, onFailure: (@MainActor () -> Void)? = nil,
                     work: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        activity = Activity(title: title)
        status = nil
        task = Task { [weak self] in
            do {
                try await work()
            } catch {
                onFailure?()
                self?.handleFailure(error)
            }
            self?.activity = nil
            self?.task = nil
        }
    }

    private func handleFailure(_ error: Error) {
        if Self.isCancellation(error) {
            setStatus("Cancelled.")
        } else {
            log.append(.error, error.localizedDescription)
            setStatus("\(error.localizedDescription) See the log for details.", isError: true)
        }
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if case .cancelled? = error as? StackAntError { return true }
        return false
    }

    private func progressHandler() -> PipelineRunner.ProgressHandler {
        { [weak self] progress in
            Task { @MainActor in self?.activity?.progress = progress }
        }
    }

    private func update(title: String, progress: StageProgress? = nil) {
        activity?.title = title
        activity?.progress = progress
    }

    func setStatus(_ text: String, isError: Bool = false, revealURLs: [URL] = []) {
        status = Status(text: text, isError: isError, revealURLs: revealURLs)
    }

    func dismissStatus(_ id: UUID) {
        if status?.id == id { status = nil }
    }
}

extension AppModel {
    /// `-StackAntUITestInput <path>` opens a video or folder at launch, so UI tests can skip the
    /// open panel. Available in every configuration.
    static var uiTestInput: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-StackAntUITestInput"), args.indices.contains(i + 1) else { return nil }
        let path = (args[i + 1] as NSString).expandingTildeInPath
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }
}

extension StackMethod {
    var title: String {
        switch self {
        case .pyramid: "Pyramid"
        case .focusStack: "focus-stack"
        case .auto: "Auto"
        }
    }
}

enum Format {
    static func duration(_ d: Duration) -> String {
        let seconds = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return seconds < 60 ? String(format: "%.1f s", seconds)
            : String(format: "%d min %02d s", Int(seconds) / 60, Int(seconds) % 60)
    }

    static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

#if DEBUG
/// Synthetic state for checking the layout while the pipeline is not wired in.
/// Enabled with the `-StackAntDemo` launch argument; never compiled into Release.
extension AppModel {
    static var demoRequested: Bool { ProcessInfo.processInfo.arguments.contains("-StackAntDemo") }

    private static func demoImage(seed: Int, width: Int = 1200, height: Int = 800) -> CGImage? {
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let hue = CGFloat(seed % 9) / 9
        ctx.setFillColor(CGColor(red: 0.10, green: 0.11 + hue * 0.1, blue: 0.14, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for i in 0..<14 {
            let t = CGFloat(i) / 14
            ctx.setFillColor(CGColor(red: 0.9 - t * 0.5, green: 0.5 + t * 0.2, blue: 0.2 + hue, alpha: 0.85))
            let r = 40 + CGFloat((i * 37 + seed * 11) % 90)
            ctx.fillEllipse(in: CGRect(x: 180 + t * 840, y: 300 + 160 * sin(t * 6 + hue * 4), width: r, height: r))
        }
        return ctx.makeImage()
    }

    /// `-StackAntAutorun <video> <outputDir> [method]`: drives open, extract, stack and export through the real
    /// pipeline and writes `autorun.log` next to the outputs. DEBUG only.
    static var autorunArguments: (video: URL, output: URL, method: StackMethod)? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-StackAntAutorun"), args.count > i + 2 else { return nil }
        let method: StackMethod = args.count > i + 3 ? (StackMethod(rawValue: args[i + 3]) ?? .pyramid) : .pyramid
        return (URL(fileURLWithPath: args[i + 1]), URL(fileURLWithPath: args[i + 2], isDirectory: true), method)
    }

    func autorun(video: URL, output: URL, method: StackMethod) async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var lines: [String] = []
        func note(_ text: String) {
            lines.append(text)
            try? lines.joined(separator: "\n").write(to: output.appending(path: "autorun.log"), atomically: true, encoding: .utf8)
        }
        func waitIdle() async { while isBusy { try? await Task.sleep(for: .milliseconds(100)) } }
        let originalMethod = prefs.settings.method
        prefs.settings.method = method
        openVideo(video)
        extract()
        try? await Task.sleep(for: .milliseconds(200))
        await waitIdle()
        note("loaded: stage=\(stage) frames=\(scores.count) kept=\(keptCount) status=\(status?.text ?? "-")")
        exportDirectory = output
        exportName = "app_stacked"
        stack()
        try? await Task.sleep(for: .milliseconds(200))
        await waitIdle()
        note("stacked: method=\(shownResult?.method.rawValue ?? "none") size=\(shownResult.map { "\($0.width)x\($0.height)" } ?? "-") status=\(status?.text ?? "-") error=\(status?.isError ?? false)")
        export(overwrite: true)
        try? await Task.sleep(for: .milliseconds(200))
        await waitIdle()
        note("exported: status=\(status?.text ?? "-") error=\(status?.isError ?? false)")
        prefs.settings.method = originalMethod
        note("done")
    }

    func loadDemo() {
        isDemo = true
        let count = 24
        var images: [String: CGImage] = [:]
        var list: [FrameScore] = []
        for i in 0..<count {
            let path = "/tmp/stackant-demo/frame_\(i).tif"
            images[path] = Self.demoImage(seed: i)
            let score = 40 + 60 * abs(sin(Double(i) / 3.2)) + Double(i % 3)
            list.append(FrameScore(index: i, path: path, score: i == 5 ? nil : score))
        }
        ThumbnailCache.provider = { url, _ in Self.demoFrames[url.path] }
        Self.demoFrames = images
        Self.demoResults = [
            "pyramid": Self.demoImage(seed: 3)!, "focus-stack": Self.demoImage(seed: 7)!,
        ]
        input = .video(URL(fileURLWithPath: "/tmp/stackant-demo/Camponotus_head.mp4"))
        videoInfo = VideoInfo(duration: 41, pixelSize: CGSize(width: 1920, height: 1080))
        loaded = LoadedFrames(source: input!, frameURLs: list.map { URL(fileURLWithPath: $0.path) }, width: 1200, height: 800)
        scores = list
        distribution = ScoreDistribution(list)
        threshold = 60
        suggestedCap = 18
        capEnabled = true
        capValue = 18
        unreadableCount = 1
        demoRefilter()
        selectedFrame = 8
        results = [
            .pyramid: StackResult(tiffURL: URL(fileURLWithPath: "/dev/null"), method: .pyramid, width: 1200, height: 800, elapsed: .seconds(12)),
            .focusStack: StackResult(tiffURL: URL(fileURLWithPath: "/dev/null"), method: .focusStack, width: 1200, height: 800, elapsed: .seconds(9)),
        ]
        shownMethod = .pyramid
        exportName = "Camponotus_head_stacked"
        exportDirectory = URL(fileURLWithPath: "/tmp/stackant-demo")
        demoPreview()
        setStatus("Compare complete. Use the switch below the image to inspect either result.")
    }

    fileprivate func demoRefilter() {
        var mask = scores.map { ($0.score ?? 0) >= threshold }
        for (i, v) in overrides where mask.indices.contains(i) { mask[i] = v }
        keptMask = mask
    }

    fileprivate func demoPreview() {
        let key: String
        let image: CGImage?
        if showsFrame, let i = selectedFrame, scores.indices.contains(i) {
            key = "frame-\(i)"
            image = Self.demoFrames[scores[i].path]
        } else {
            let m = shownMethod ?? .pyramid
            key = "result-\(m.rawValue)"
            image = Self.demoResults[m.rawValue]
        }
        if let image { display = DisplayImage(id: key, image: image, isFullResolution: true) }
    }

    nonisolated(unsafe) static var demoFrames: [String: CGImage] = [:]
    nonisolated(unsafe) static var demoResults: [String: CGImage] = [:]
}
#endif
