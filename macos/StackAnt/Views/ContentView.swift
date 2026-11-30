import AppKit
import StackAntCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var model = AppModel()
    @State private var dropTargeted = false
    @Environment(\.openWindow) private var openWindow
    /// Only the first window opens the launch-argument input, not every new window.
    @MainActor private static var didOpenUITestInput = false

    var body: some View {
        NavigationSplitView {
            FrameSidebar(model: model)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } detail: {
            PreviewPane(model: model)
        }
        .navigationTitle(model.title)
        .navigationSubtitle(model.subtitle)
        .inspector(isPresented: $model.showInspector) {
            InspectorView(model: model)
                .inspectorColumnWidth(min: 290, ideal: 330, max: 440)
        }
        .toolbar { MainToolbar(model: model) }
        .fileImporter(
            isPresented: $model.showImporter,
            allowedContentTypes: model.importerKind == .video ? Self.videoTypes : [.folder],
            allowsMultipleSelection: false
        ) { model.handleImport($0) }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isBusy, !urls.isEmpty else { return false }
            model.open(urls)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay { if dropTargeted { DropHighlight() } }
        .confirmationDialog(
            "Replace existing files?",
            isPresented: Binding(
                get: { !model.pendingOverwrite.isEmpty },
                set: { if !$0 { model.pendingOverwrite = [] } }
            ),
            titleVisibility: .visible
        ) {
            Button("Replace", role: .destructive) {
                model.pendingOverwrite = []
                model.export(overwrite: true)
            }
            Button("Cancel", role: .cancel) { model.pendingOverwrite = [] }
        } message: {
            Text("\(model.pendingOverwrite.joined(separator: ", ")) already exists in the destination folder.")
        }
        .focusedSceneValue(\.appModel, model)
        .task {
            AppLifecycle.openWindow = openWindow
            if let url = AppModel.uiTestInput, !Self.didOpenUITestInput {
                Self.didOpenUITestInput = true
                model.open([url])
            }
        }
        #if DEBUG
        .task {
            if AppModel.demoRequested { model.loadDemo() }
            if let run = AppModel.autorunArguments { await model.autorun(video: run.video, output: run.output, method: run.method) }
        }
        #endif
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.shutdown()
        }
        .onDisappear { model.shutdown() }
    }

    private static let videoTypes: [UTType] = {
        var types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie, .avi]
        for ext in ["mkv", "mts", "m2ts"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }()
}

private struct DropHighlight: View {
    var body: some View {
        ConcentricRectangle()
            .stroke(.tint, lineWidth: 3)
            .padding(6)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct MainToolbar: ToolbarContent {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(Preferences.self) private var prefs

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Menu {
                Button("Open Video…", systemImage: "film") { model.presentImporter(.video) }
                Button("Open Image Folder…", systemImage: "folder") { model.presentImporter(.folder) }
                if !prefs.recentPaths.isEmpty {
                    Divider()
                    ForEach(prefs.recentURLs, id: \.path) { url in
                        Button(url.lastPathComponent) { model.open([url]) }
                    }
                }
            } label: {
                Label("Open", systemImage: "plus")
            } primaryAction: {
                model.presentImporter(.video)
            }
            .disabled(model.isBusy)
            .accessibilityIdentifier("toolbar.open")
            .help("Open a video or a folder of images")
        }

        ToolbarItem(placement: .primaryAction) {
            Button("Compare", systemImage: "square.split.2x1") { model.compare() }
                .disabled(model.stage != .ready || model.isBusy || !model.focusStackUsable)
                .help(model.focusStackUsable
                      ? "Stack with both methods and compare the results"
                      : "Compare needs focus-stack, which is not installed")
                .accessibilityIdentifier("toolbar.compare")
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            PrimaryActionButton(model: model)
        }
        // The prominent button carries its own glass; a shared capsule around it would double it.
        .sharedBackgroundVisibility(.hidden)

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItemGroup(placement: .primaryAction) {
            Button("Export", systemImage: "square.and.arrow.up") { model.export() }
                .disabled(!model.canExport)
                .help("Export the stacked image")
                .accessibilityIdentifier("toolbar.export")
            Button("Log", systemImage: "text.alignleft") { openWindow(id: WindowID.log) }
                .help("Show the log")
                .accessibilityIdentifier("toolbar.log")
        }

        ToolbarSpacer(.fixed, placement: .primaryAction)

        ToolbarItem(placement: .primaryAction) {
            Button("Inspector", systemImage: "sidebar.trailing") { model.showInspector.toggle() }
                .help("Show or hide the inspector")
                .accessibilityIdentifier("toolbar.inspector")
        }
    }
}

/// The single prominent action: Extract, then Stack; Cancel while a job runs.
private struct PrimaryActionButton: View {
    let model: AppModel

    var body: some View {
        if model.isBusy {
            Button("Cancel", systemImage: "xmark") { model.cancel() }
                .labelStyle(.titleAndIcon)
                .help("Cancel the running step")
                .accessibilityIdentifier("toolbar.cancel")
        } else {
            switch model.stage {
            case .empty:
                Button("Open", systemImage: "folder") { model.presentImporter(.video) }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("toolbar.openPrimary")
            case .awaitingExtraction:
                Button(model.isVideoInput ? "Extract" : "Load", systemImage: "film.stack") { model.extract() }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glassProminent)
                    .accessibilityIdentifier("toolbar.extract")
            case .ready:
                Button("Stack", systemImage: "square.stack.3d.down.forward") { model.stack() }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.glassProminent)
                    .disabled(model.keptCount == 0)
                    .accessibilityIdentifier("toolbar.stack")
            }
        }
    }
}
