import Foundation
import Observation
import StackAntCore

/// Persisted user defaults shared by the main window, the batch window and the
/// Settings scene. Struct-valued settings are stored as one JSON blob.
@MainActor @Observable
final class Preferences {
    static let shared = Preferences()

    private enum Key {
        static let settings = "settings.v1"
        static let filterK = "filter.k"
        static let skipExisting = "batch.skipExisting"
        static let exportToSource = "export.toSourceFolder"
        static let exportFolder = "export.customFolder"
        static let reveal = "export.revealAfter"
        static let recents = "recents.v1"
    }

    var settings: BatchSettings {
        didSet { save() }
    }
    var filterK: Double {
        didSet { defaults.set(filterK, forKey: Key.filterK) }
    }
    var skipExisting: Bool {
        didSet { defaults.set(skipExisting, forKey: Key.skipExisting) }
    }
    /// true: export next to the source (the Python app's behaviour); false: `customExportFolder`.
    var exportToSourceFolder: Bool {
        didSet { defaults.set(exportToSourceFolder, forKey: Key.exportToSource) }
    }
    var customExportFolder: String {
        didSet { defaults.set(customExportFolder, forKey: Key.exportFolder) }
    }
    var revealAfterExport: Bool {
        didSet { defaults.set(revealAfterExport, forKey: Key.reveal) }
    }
    private(set) var recentPaths: [String]
    private let defaults: UserDefaults

    /// `-StackAntUITest YES` runs on an empty, throwaway defaults domain so UI tests start from
    /// the factory settings and never touch the user's own.
    static var isUITest: Bool {
        ProcessInfo.processInfo.arguments.contains("-StackAntUITest")
    }

    init() {
        if Self.isUITest {
            let suite = "io.github.camponotus-vagus.StackAnt.uitest"
            let volatile = UserDefaults(suiteName: suite) ?? .standard
            volatile.removePersistentDomain(forName: suite)
            defaults = volatile
        } else {
            defaults = .standard
        }
        let d = defaults
        var loaded = BatchSettings(
            method: .pyramid,
            focusParams: FocusStackParams(noOpenCL: true)
        )
        if let data = d.data(forKey: Key.settings),
           let decoded = try? JSONDecoder().decode(BatchSettings.self, from: data) {
            loaded = decoded
        }
        loaded.extractDecimation = max(1, loaded.extractDecimation)
        settings = loaded
        filterK = d.object(forKey: Key.filterK) as? Double ?? 1.0
        skipExisting = d.object(forKey: Key.skipExisting) as? Bool ?? true
        exportToSourceFolder = d.object(forKey: Key.exportToSource) as? Bool ?? true
        customExportFolder = d.string(forKey: Key.exportFolder) ?? ""
        revealAfterExport = d.object(forKey: Key.reveal) as? Bool ?? false
        recentPaths = d.stringArray(forKey: Key.recents) ?? []
    }

    var recentURLs: [URL] {
        recentPaths.map { URL(fileURLWithPath: $0) }
    }

    func noteRecent(_ url: URL) {
        var list = recentPaths.filter { $0 != url.path }
        list.insert(url.path, at: 0)
        recentPaths = Array(list.prefix(10))
        defaults.set(recentPaths, forKey: Key.recents)
    }

    func clearRecents() {
        recentPaths = []
        defaults.removeObject(forKey: Key.recents)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Key.settings)
        }
    }
}
