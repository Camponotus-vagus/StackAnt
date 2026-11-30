import StackAntCore
import SwiftUI

struct BatchView: View {
    @Bindable var model: BatchModel
    @Bindable private var prefs = Preferences.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            if model.items.isEmpty {
                ContentUnavailableView {
                    Label("Choose a Folder of Videos", systemImage: "film.stack")
                } description: {
                    Text("Every video in the folder is extracted, filtered, stacked and exported next to its source.")
                } actions: {
                    Button("Choose Folder…") { model.showImporter = true }
                }
            } else {
                queue
            }
            footer
        }
        .navigationTitle("Batch")
        .navigationSubtitle(model.folder?.abbreviatedPath ?? "")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Choose Folder", systemImage: "folder") { model.showImporter = true }
                    .disabled(model.isRunning)
                    .help("Choose a folder of videos")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Remove", systemImage: "minus.circle") { model.removeSelected() }
                    .disabled(model.isRunning || model.selection.isEmpty)
                    .help("Remove the selected videos from the queue")
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                if model.isRunning {
                    Button("Cancel", systemImage: "xmark") { model.cancel() }
                        .labelStyle(.titleAndIcon)
                } else {
                    Button("Run", systemImage: "play.fill") { model.start() }
                        .labelStyle(.titleAndIcon)
                        .buttonStyle(.glassProminent)
                        .disabled(!model.canRun)
                }
            }
        }
        .fileImporter(isPresented: $model.showImporter, allowedContentTypes: [.folder]) {
            model.chooseFolder($0.map { [$0] })
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !model.isRunning, let url = urls.first,
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
            model.load(folder: url)
            return true
        }
        .onChange(of: prefs.skipExisting) { model.refreshSkipPreview() }
        .onChange(of: prefs.settings.export) { model.refreshSkipPreview() }
        .onDisappear { model.shutdown() }
    }

    private var queue: some View {
        Table(model.items, selection: $model.selection) {
            TableColumn("Video") { item in
                Text(URL(fileURLWithPath: item.videoPath).lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
            }
            TableColumn("Status") { item in
                StatusLabel(status: model.willSkip.contains(item.videoPath) && item.status == .pending ? nil : item.status,
                            willSkip: model.willSkip.contains(item.videoPath) && item.status == .pending)
            }
            .width(min: 90, ideal: 110, max: 140)
            TableColumn("Detail") { item in
                HStack {
                    Text(detail(for: item)).foregroundStyle(.secondary).lineLimit(1)
                    if !item.outputPaths.isEmpty {
                        Button("Show in Finder", systemImage: "magnifyingglass.circle") { model.reveal(item) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        .onDeleteCommand { model.removeSelected() }
    }

    private func detail(for item: BatchItem) -> String {
        if !item.message.isEmpty { return item.message }
        if item.status == .running { return item.step }
        return ""
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Uses the current settings: \(model.settingsSummary)")
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                SettingsLink { Text("Settings…") }
            }
            Toggle("Skip videos that are already exported", isOn: $prefs.skipExisting)
                .disabled(model.isRunning)
            if model.isRunning || model.doneCount > 0 {
                ProgressView(value: model.fraction) {
                    Text(model.isRunning
                         ? (model.currentStep.isEmpty ? "Working…" : model.currentStep)
                         : (model.summary ?? ""))
                        .font(.callout)
                } currentValueLabel: {
                    Text("\(model.doneCount) of \(model.items.count)").monospacedDigit()
                }
            } else if let summary = model.summary {
                Text(summary).font(.callout)
            }
        }
        .padding(16)
    }
}

private struct StatusLabel: View {
    let status: BatchItemStatus?
    let willSkip: Bool

    var body: some View {
        if willSkip {
            Label("Will skip", systemImage: "arrow.uturn.forward.circle").foregroundStyle(.secondary)
        } else if let status {
            switch status {
            case .pending: Label("Pending", systemImage: "clock").foregroundStyle(.secondary)
            case .running: Label("Running", systemImage: "gearshape.2").foregroundStyle(.tint)
            case .done: Label("Done", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Label("Failed", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            case .skipped: Label("Skipped", systemImage: "arrow.uturn.forward.circle").foregroundStyle(.secondary)
            case .cancelled: Label("Cancelled", systemImage: "xmark.circle").foregroundStyle(.secondary)
            }
        }
    }
}
