import AppKit
import StackAntCore
import StackAntIO
import SwiftUI

@main
struct StackAntApp: App {
    @State private var batch = BatchModel()

    init() {
        AppLifecycle.install()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(Preferences.shared)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1360, height: 860)
        .commands { AppCommands() }

        Window("Batch", id: WindowID.batch) {
            BatchView(model: batch)
                .environment(Preferences.shared)
                .frame(minWidth: 640, minHeight: 420)
        }
        .defaultSize(width: 760, height: 520)

        Window("Log", id: WindowID.log) {
            LogView()
                .frame(minWidth: 480, minHeight: 280)
        }
        .defaultSize(width: 720, height: 420)

        Settings {
            SettingsView()
                .environment(Preferences.shared)
        }
    }
}

enum WindowID {
    static let batch = "batch"
    static let log = "log"
}

@MainActor
enum AppLifecycle {
    private static var terminationSource: DispatchSourceSignal?

    static func install() {
        // Frames of a crashed or killed session stay in the temp folder otherwise (gigabytes per video).
        Task.detached(priority: .background) { TempWorkspace.shared.sweepStale() }

        // `kill <pid>` would skip willTerminate and the atexit cleanup; quit the normal way instead.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { NSApplication.shared.terminate(nil) }
        }
        source.resume()
        terminationSource = source
    }
}
