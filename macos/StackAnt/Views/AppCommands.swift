import AppKit
import StackAntCore
import SwiftUI

struct AppCommands: Commands {
    let batch: BatchModel
    @FocusedValue(\.appModel) private var model: AppModel?
    @Environment(\.openWindow) private var openWindow
    private var prefs: Preferences { .shared }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About \(AppInfo.name)") { AboutPanel.show() }
        }

        CommandGroup(replacing: .newItem) {
            Button("Open Video…") { model?.presentImporter(.video) }
                .keyboardShortcut("o")
                .disabled(model == nil || model?.isBusy == true)
            Button("Open Image Folder…") { model?.presentImporter(.folder) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(model == nil || model?.isBusy == true)
            Menu("Open Recent") {
                ForEach(prefs.recentURLs, id: \.path) { url in
                    Button(url.lastPathComponent) { model?.open([url]) }
                }
                if !prefs.recentPaths.isEmpty { Divider() }
                Button("Clear Menu") { prefs.clearRecents() }
                    .disabled(prefs.recentPaths.isEmpty)
            }
            .disabled(model == nil || model?.isBusy == true)
            Divider()
            Button(batch.menuStatus.map { "Batch (\($0))…" } ?? "Batch…") { openWindow(id: WindowID.batch) }
                .keyboardShortcut("b", modifiers: [.command, .shift])
            Button("Cancel Batch") { batch.cancel() }
                .disabled(!batch.isRunning)
        }

        CommandGroup(after: .importExport) {
            Button("Export Stacked Image…") { model?.export() }
                .keyboardShortcut("e")
                .disabled(model?.canExport != true)
        }

        CommandMenu("Stack") {
            Button(model?.isVideoInput == false ? "Load Images" : "Extract Frames") { model?.extract() }
                .disabled(model?.stage != .awaitingExtraction || model?.isBusy == true)
            Button("Stack Frames") { model?.stack() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model?.stage != .ready || model?.isBusy == true)
            Button("Compare Methods") { model?.compare() }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(model?.stage != .ready || model?.isBusy == true || model?.focusStackUsable != true)
            Divider()
            Button("Cancel") { model?.cancel() }
                .keyboardShortcut(".")
                .disabled(model?.isBusy != true)
        }

        CommandGroup(after: .toolbar) {
            Button("Zoom In") { model?.zoomIn() }
                .keyboardShortcut("+")
                .disabled(model?.display == nil)
            Button("Zoom Out") { model?.zoomOut() }
                .keyboardShortcut("-")
                .disabled(model?.display == nil)
            Button("Fit to Window") { model?.zoomToFit() }
                .keyboardShortcut("0")
                .disabled(model?.display == nil)
            Button("Actual Size") { model?.zoomToActualSize() }
                .keyboardShortcut("1")
                .disabled(model?.display == nil)
            Divider()
            Button(model?.showsFrame == true ? "Show Stacked Result" : "Show Input Frame") {
                model?.showInputFrame.toggle()
            }
            .keyboardShortcut("v", modifiers: [])
            .disabled(model?.shownResult == nil)
            Divider()
            Button("Show Log") { openWindow(id: WindowID.log) }
                .keyboardShortcut("l", modifiers: [.command, .option])
        }

        CommandGroup(replacing: .help) {
            Link("StackAnt on GitHub", destination: URL(string: "https://github.com/Camponotus-vagus/StackAnt")!)
        }
    }
}

enum AboutPanel {
    @MainActor static func show() {
        let credits = NSAttributedString(
            string: "Focus stacking for macro photography of insects, from a focus-pull video or a folder of frames.\n\nMIT License. StackAnt is an independent personal project and is not affiliated with any institution or employer.",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: AppInfo.name,
            .applicationVersion: AppInfo.version,
            .version: "",
            .credits: credits,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© 2026 Francesco. MIT License.",
        ])
    }
}
