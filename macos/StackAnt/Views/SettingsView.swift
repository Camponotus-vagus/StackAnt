import AppKit
import StackAntCore
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings() }
            Tab("Stacking", systemImage: "square.stack.3d.down.forward") { StackingSettings() }
            Tab("Export", systemImage: "square.and.arrow.up") { ExportSettings() }
            Tab("Tools", systemImage: "wrench.and.screwdriver") { ToolsSettings() }
        }
        .scenePadding()
        .frame(width: 520, height: 440)
    }
}

private struct GeneralSettings: View {
    @Bindable private var prefs = Preferences.shared

    var body: some View {
        Form {
            Section("Frames") {
                Stepper(value: $prefs.settings.extractDecimation, in: 1...100) {
                    LabeledContent("Keep every Nth frame") {
                        Text("\(prefs.settings.extractDecimation)").monospacedDigit()
                    }
                }
                Stepper(value: $prefs.filterK, in: 0...3, step: 0.1) {
                    LabeledContent("Auto threshold k") {
                        Text(prefs.filterK, format: .number.precision(.fractionLength(1))).monospacedDigit()
                    }
                }
                Text("The auto threshold is the mean sharpness minus k standard deviations.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Batch") {
                Picker("Frame cap per video", selection: Binding(
                    get: { prefs.settings.cap != nil },
                    set: { prefs.settings.cap = $0 ? 75 : nil }
                )) {
                    Text("Suggested per video").tag(false)
                    Text("Fixed").tag(true)
                }
                if let cap = prefs.settings.cap {
                    Stepper(value: Binding(get: { cap }, set: { prefs.settings.cap = $0 }), in: 1...1000) {
                        LabeledContent("Keep at most") { Text("\(cap)").monospacedDigit() }
                    }
                }
                Toggle("Skip videos that are already exported", isOn: $prefs.skipExisting)
            }
        }
        .formStyle(.grouped)
    }
}

private struct StackingSettings: View {
    @Bindable private var prefs = Preferences.shared
    private let tools = ToolStatus.shared

    var body: some View {
        Form {
            Section("Default method and parameters") {
                StackParametersFields(prefs: prefs, focusStackAvailable: tools.focusStack)
            }
        }
        .formStyle(.grouped)
        .task { await tools.refreshIfNeeded() }
    }
}

private struct ExportSettings: View {
    @Bindable private var prefs = Preferences.shared
    @State private var choosingFolder = false

    var body: some View {
        Form {
            Section("Formats") {
                Toggle("TIFF (16-bit)", isOn: $prefs.settings.export.tiff)
                Toggle("JPEG", isOn: $prefs.settings.export.jpeg)
                if prefs.settings.export.jpeg {
                    Slider(
                        value: Binding(
                            get: { Double(prefs.settings.export.jpegQuality) },
                            set: { prefs.settings.export.jpegQuality = Int($0.rounded()) }
                        ),
                        in: 60...100, step: 1
                    ) {
                        Text("JPEG quality \(prefs.settings.export.jpegQuality)")
                    }
                }
            }
            Section("Destination") {
                Picker("Save to", selection: $prefs.exportToSourceFolder) {
                    Text("Next to the source").tag(true)
                    Text("A fixed folder").tag(false)
                }
                if !prefs.exportToSourceFolder {
                    LabeledContent("Folder") {
                        Text(prefs.customExportFolder.isEmpty ? "Not set" : (prefs.customExportFolder as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.head)
                    }
                    Button("Choose Folder…") { choosingFolder = true }
                }
                Toggle("Reveal in Finder after exporting", isOn: $prefs.revealAfterExport)
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { prefs.customExportFolder = url.path }
        }
    }
}

private struct ToolsSettings: View {
    private let tools = ToolStatus.shared

    var body: some View {
        Form {
            Section("External tools") {
                LabeledContent("AVFoundation") {
                    Label("Built in", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                LabeledContent("ffmpeg") { badge(tools.ffmpeg, optional: "Fallback for formats AVFoundation cannot open") }
                LabeledContent("focus-stack") { badge(tools.focusStack, optional: "Second stacking method") }
                if tools.focusStack == false { FocusStackHint() }
                if tools.ffmpeg == false {
                    Text("Install ffmpeg with Homebrew: brew install ffmpeg")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Button("Check Again", systemImage: "arrow.clockwise") { Task { await tools.refresh() } }
        }
        .formStyle(.grouped)
        .task { await tools.refresh() }
    }

    @ViewBuilder
    private func badge(_ available: Bool?, optional note: String) -> some View {
        switch available {
        case true?: Label("Found", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case false?: Label("Not found", systemImage: "minus.circle").foregroundStyle(.secondary).help(note)
        case nil: ProgressView().controlSize(.small)
        }
    }
}
