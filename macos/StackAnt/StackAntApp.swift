import AppKit
import StackAntCore
import StackAntIO
import SwiftUI

@main
struct StackAntApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var batch = BatchModel.shared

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
        .commands { AppCommands(batch: batch) }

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
    /// Captured from the first main window so AppKit callbacks (Dock menu) can open SwiftUI windows.
    static var openWindow: OpenWindowAction?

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

/// Keeps a running batch alive until the user explicitly quits, and asks first.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// `-StackAntAppearance light|dark` pins the app's appearance, for UI tests and screenshots.
    func applicationWillFinishLaunching(_ notification: Notification) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-StackAntAppearance"), args.indices.contains(i + 1) else { return }
        switch args[i + 1].lowercased() {
        case "light": NSApplication.shared.appearance = NSAppearance(named: .aqua)
        case "dark": NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
    }

    /// `-StackAntUITestBatchFolder <path>` queues a folder in the Batch window, so UI tests can
    /// skip the open panel.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-StackAntUITestBatchFolder"), args.indices.contains(i + 1) else { return }
        let path = (args[i + 1] as NSString).expandingTildeInPath
        guard !path.isEmpty else { return }
        BatchModel.shared.load(folder: URL(fileURLWithPath: path, isDirectory: true))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let batch = BatchModel.shared
        guard batch.isRunning else { return .terminateNow }
        // Re-entry while waiting for cancellation (a second Quit, or SIGTERM): keep waiting.
        if isWaitingToQuit { return .terminateLater }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "A batch is still running"
        alert.informativeText = "\(batch.menuStatus ?? "Work in progress"). Quitting cancels the batch; videos already finished keep their exported files."
        alert.addButton(withTitle: "Quit and Cancel Batch")
        alert.addButton(withTitle: "Keep Running")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }

        isWaitingToQuit = true
        batch.cancel {
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private var isWaitingToQuit = false

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let status = BatchModel.shared.menuStatus else { return nil }
        let menu = NSMenu()
        let item = NSMenuItem(title: "Batch: \(status)", action: #selector(showBatch), keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return menu
    }

    @objc private func showBatch() {
        NSApplication.shared.activate()
        AppLifecycle.openWindow?(id: WindowID.batch)
    }
}
