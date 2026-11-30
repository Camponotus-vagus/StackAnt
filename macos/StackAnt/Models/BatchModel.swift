import AppKit
import Observation
import StackAntCore
import StackAntPipeline

/// State of the Batch window: queue, per-item status and the running Task.
///
/// Owned by the app, not the window: closing the Batch window leaves the run going, and
/// reopening it shows the live queue. Only Cancel or quitting the app stops it.
@MainActor @Observable
final class BatchModel {
    static let shared = BatchModel()

    private let prefs = Preferences.shared

    private(set) var folder: URL?
    private(set) var items: [BatchItem] = []
    private(set) var willSkip: Set<String> = []
    var selection: Set<String> = []
    private(set) var isRunning = false
    private(set) var summary: String?
    private(set) var currentStep: String = ""
    var showImporter = false

    private var task: Task<Void, Never>?
    private var runCompletion: [@MainActor () -> Void] = []

    var doneCount: Int {
        items.filter { [.done, .failed, .skipped, .cancelled].contains($0.status) }.count
    }

    var fraction: Double {
        items.isEmpty ? 0 : Double(doneCount) / Double(items.count)
    }

    var canRun: Bool { !items.isEmpty && !isRunning }

    var settingsSummary: String {
        let s = prefs.settings
        let cap = s.cap.map(String.init) ?? "auto"
        let formats = [s.export.tiff ? "TIFF" : nil, s.export.jpeg ? "JPEG" : nil]
            .compactMap { $0 }.joined(separator: " + ")
        return "\(s.method.title), keep every \(s.extractDecimation) frame(s), cap \(cap), \(formats.isEmpty ? "no export" : formats)"
    }

    func chooseFolder(_ result: Result<[URL], Error>) {
        guard !isRunning, case .success(let urls) = result, let url = urls.first else { return }
        load(folder: url)
    }

    func load(folder url: URL) {
        folder = url
        summary = nil
        currentStep = ""
        items = BatchController.discoverVideos(in: url).map { BatchItem(videoPath: $0.path) }
        selection = []
        refreshSkipPreview()
    }

    func refreshSkipPreview() {
        guard prefs.skipExisting else {
            willSkip = []
            return
        }
        let export = prefs.settings.export
        willSkip = Set(items.compactMap { item in
            let targets = BatchController.outputTargets(for: URL(fileURLWithPath: item.videoPath), export: export)
            let done = !targets.isEmpty && targets.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }
            return done ? item.videoPath : nil
        })
    }

    func removeSelected() {
        guard !isRunning else { return }
        items.removeAll { selection.contains($0.videoPath) }
        selection = []
        refreshSkipPreview()
    }

    func start() {
        guard canRun else { return }
        for index in items.indices {
            items[index].status = .pending
            items[index].step = ""
            items[index].message = ""
            items[index].outputPaths = []
        }
        summary = nil
        currentStep = ""
        isRunning = true
        updateDockTile()
        let controller = BatchController(
            videos: items.map { URL(fileURLWithPath: $0.videoPath) },
            settings: prefs.settings,
            skipExisting: prefs.skipExisting
        )
        task = Task { [weak self] in
            await controller.run(events: { event in
                Task { @MainActor in self?.handle(event) }
            })
            // Events are delivered through unstructured Tasks; let the last ones land first.
            await Task.yield()
            self?.finishRun()
        }
    }

    private func finishRun() {
        isRunning = false
        task = nil
        updateDockTile()
        if !NSApplication.shared.isActive {
            NSApplication.shared.requestUserAttention(.informationalRequest)
        }
        let waiting = runCompletion
        runCompletion = []
        for done in waiting { done() }
    }

    /// Cancels a running batch and calls `completion` once it has stopped (immediately when idle).
    func cancel(then completion: @escaping @MainActor () -> Void) {
        guard isRunning else {
            completion()
            return
        }
        runCompletion.append(completion)
        cancel()
    }

    /// "3/10" on the Dock icon while a batch runs, so it stays visible with the window closed.
    private func updateDockTile() {
        let tile = NSApplication.shared.dockTile
        tile.badgeLabel = isRunning ? "\(doneCount)/\(items.count)" : nil
        tile.display()
    }

    /// Short state for menus: nil when idle.
    var menuStatus: String? {
        guard isRunning else { return nil }
        return "\(doneCount) of \(items.count) done"
    }

    func cancel() {
        guard isRunning else { return }
        currentStep = "Cancelling after the current step"
        task?.cancel()
    }

    private func handle(_ event: BatchEvent) {
        switch event {
        case .itemUpdated(let item):
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index] = item
            }
            if isRunning { updateDockTile() }
            if item.status == .running {
                currentStep = "\(URL(fileURLWithPath: item.videoPath).lastPathComponent): \(item.step)"
            }
        case .log(let level, let text):
            LogStore.shared.append(level, text)
        case .finished(let done, let failed, let skipped, let cancelled):
            var parts = ["\(done) done"]
            if failed > 0 { parts.append("\(failed) failed") }
            if skipped > 0 { parts.append("\(skipped) skipped") }
            if cancelled > 0 { parts.append("\(cancelled) cancelled") }
            summary = parts.joined(separator: ", ")
            currentStep = ""
        }
    }

    func reveal(_ item: BatchItem) {
        let urls = item.outputPaths.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }
}
