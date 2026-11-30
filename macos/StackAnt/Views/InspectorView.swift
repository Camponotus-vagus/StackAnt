import StackAntCore
import SwiftUI

struct InspectorView: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            InputSection(model: model)
            if model.stage == .ready {
                FilterSection(model: model)
            }
            StackSection(model: model)
            ExportSection(model: model)
        }
        .formStyle(.grouped)
    }
}

private struct InputSection: View {
    @Bindable var model: AppModel
    @Bindable private var prefs = Preferences.shared

    var body: some View {
        Section("Input") {
            if let name = model.inputName {
                LabeledContent(model.isVideoInput ? "Video" : "Folder") {
                    Text(name).lineLimit(1).truncationMode(.middle)
                }
                if model.isVideoInput, let info = model.videoInfo {
                    if let size = info.pixelSize, size.width > 0 {
                        LabeledContent("Size", value: "\(Int(size.width)) × \(Int(size.height)) px")
                    }
                    if let duration = info.duration {
                        LabeledContent("Duration", value: Format.clock(duration))
                    }
                }
                if let loaded = model.loaded {
                    LabeledContent("Frames", value: "\(loaded.frameURLs.count) at \(loaded.width) × \(loaded.height)")
                }
            } else {
                Text("No input loaded.").foregroundStyle(.secondary)
            }
            if model.isVideoInput {
                Stepper(value: $prefs.settings.extractDecimation, in: 1...100) {
                    LabeledContent("Keep every") {
                        Text(ordinal(prefs.settings.extractDecimation) + " frame").monospacedDigit()
                    }
                }
                .help("1 keeps every frame, 3 keeps every third, and so on")
                .disabled(model.isBusy || model.loaded != nil)
                Button("Extract Frames", systemImage: "film.stack") { model.extract() }
                    .disabled(model.stage != .awaitingExtraction || model.isBusy)
                if model.loaded != nil {
                    Text("Open the video again to extract with a different setting.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if model.stage == .awaitingExtraction {
                Button("Load Images", systemImage: "photo.stack") { model.extract() }
                    .disabled(model.isBusy)
            }
        }
    }

    private func ordinal(_ n: Int) -> String {
        n.formatted(.number.notation(.automatic)) + (n == 1 ? "st" : n == 2 ? "nd" : n == 3 ? "rd" : "th")
    }
}

private struct FilterSection: View {
    @Bindable var model: AppModel
    @Bindable private var prefs = Preferences.shared

    var body: some View {
        Section("Filter") {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent("Blur threshold") {
                    Text(model.threshold, format: .number.precision(.fractionLength(1)))
                        .monospacedDigit()
                }
                Slider(
                    value: Binding(get: { model.threshold }, set: { model.threshold = $0; model.refilter() }),
                    in: model.scoreRange
                )
                .accessibilityLabel("Blur threshold")
                .help("Frames less sharp than this are rejected")
            }
            Stepper(value: $prefs.filterK, in: 0...3, step: 0.1) {
                LabeledContent("Auto threshold k") {
                    Text(prefs.filterK, format: .number.precision(.fractionLength(1))).monospacedDigit()
                }
            }
            .help("Auto threshold = mean sharpness minus k standard deviations")
            Button("Apply Auto Threshold", systemImage: "wand.and.sparkles") { model.applyAutoThreshold() }

            Toggle(isOn: Binding(get: { model.capEnabled }, set: { model.capEnabled = $0; model.refilter() })) {
                Text("Cap kept frames")
            }
            if model.capEnabled {
                Stepper(
                    value: Binding(get: { model.capValue }, set: { model.capValue = $0; model.refilter() }),
                    in: 1...max(model.scores.count, 1)
                ) {
                    LabeledContent("Keep at most") { Text("\(model.capValue)").monospacedDigit() }
                }
                if model.suggestedCap != model.capValue {
                    Button("Use Suggested (\(model.suggestedCap))") { model.useSuggestedCap() }
                }
            } else if model.suggestedCap < model.scores.count {
                Text("Suggested cap for this video: \(model.suggestedCap)")
                    .font(.caption).foregroundStyle(.secondary)
            }

            LabeledContent("Kept") {
                Text("\(model.keptCount) of \(model.scores.count)").monospacedDigit()
            }
            if model.unreadableCount > 0 {
                Label("\(model.unreadableCount) unreadable frame(s) excluded", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

private struct StackSection: View {
    @Bindable var model: AppModel
    @Bindable private var prefs = Preferences.shared

    var body: some View {
        Section("Stack") {
            StackParametersFields(prefs: prefs, focusStackAvailable: model.tools.focusStack)
            Button("Stack Frames", systemImage: "square.stack.3d.down.forward") { model.stack() }
                .disabled(model.stage != .ready || model.isBusy || model.keptCount == 0)
            Button("Compare Methods", systemImage: "square.split.2x1") { model.compare() }
                .disabled(model.stage != .ready || model.isBusy || !model.focusStackUsable)
                .help("Run both methods and switch between the results in the preview")
        }
    }
}

/// Method picker plus the Pyramid and focus-stack parameter groups. Shared by the
/// inspector and the Settings window.
struct StackParametersFields: View {
    @Bindable var prefs: Preferences
    let focusStackAvailable: Bool?

    private var focusUsable: Bool { focusStackAvailable != false }

    var body: some View {
        Picker("Method", selection: Binding(
            get: { prefs.settings.method },
            set: { new in
                if new == .focusStack, !focusUsable { return }
                prefs.settings.method = new
            }
        )) {
            Text("Pyramid").tag(StackMethod.pyramid)
            Text("focus-stack").tag(StackMethod.focusStack)
            Text("Auto").tag(StackMethod.auto)
        }
        .pickerStyle(.segmented)
        .help("Auto picks Pyramid for stacks up to 50 frames at 2K, focus-stack otherwise")

        if !focusUsable { FocusStackHint() }

        DisclosureGroup("Pyramid options") {
            Toggle("Automatic depth", isOn: Binding(
                get: { prefs.settings.pyramidParams.depth == nil },
                set: { prefs.settings.pyramidParams.depth = $0 ? nil : 6 }
            ))
            if let depth = prefs.settings.pyramidParams.depth {
                Stepper(value: Binding(
                    get: { depth },
                    set: { prefs.settings.pyramidParams.depth = $0 }
                ), in: 1...12) {
                    LabeledContent("Levels") { Text("\(depth)").monospacedDigit() }
                }
            }
            Stepper(value: $prefs.settings.pyramidParams.guidedRadius, in: 4...32) {
                LabeledContent("Guided-filter radius") {
                    Text("\(prefs.settings.pyramidParams.guidedRadius)").monospacedDigit()
                }
            }
            .help("Higher radius gives smoother transitions, with a small risk of losing fine detail")
            Toggle("Align frames", isOn: $prefs.settings.pyramidParams.align)
                .help("Register each frame to the first before fusing")
        }

        DisclosureGroup("focus-stack options") {
            Group {
                Stepper(value: $prefs.settings.focusParams.consistency, in: 0...2) {
                    LabeledContent("Consistency") {
                        Text("\(prefs.settings.focusParams.consistency)").monospacedDigit()
                    }
                }
                Toggle("Denoise", isOn: $prefs.settings.focusParams.denoise)
                Stepper(value: $prefs.settings.focusParams.sharpStrength, in: 0...3) {
                    LabeledContent("Sharpen") {
                        Text("\(prefs.settings.focusParams.sharpStrength)").monospacedDigit()
                    }
                }
                Toggle("CPU only (no OpenCL)", isOn: $prefs.settings.focusParams.noOpenCL)
                    .help("OpenCL is deprecated on macOS and unreliable with focus-stack")
            }
            .disabled(!focusUsable)
        }
    }
}

struct FocusStackHint: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("focus-stack is not installed", systemImage: "exclamationmark.triangle")
                .font(.callout)
            Text("Build it from the project page and put the binary in ~/.local/bin or on your PATH. Pyramid works without it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Link("PetteriAimonen/focus-stack", destination: URL(string: "https://github.com/PetteriAimonen/focus-stack")!)
                .font(.caption)
        }
    }
}

private struct ExportSection: View {
    @Bindable var model: AppModel
    @Bindable private var prefs = Preferences.shared

    var body: some View {
        Section("Export") {
            Toggle("TIFF (16-bit)", isOn: $prefs.settings.export.tiff)
            Toggle("JPEG", isOn: $prefs.settings.export.jpeg)
            if prefs.settings.export.jpeg {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("JPEG quality") {
                        Text("\(prefs.settings.export.jpegQuality)").monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { Double(prefs.settings.export.jpegQuality) },
                            set: { prefs.settings.export.jpegQuality = Int($0.rounded()) }
                        ),
                        in: 60...100, step: 1
                    )
                    .accessibilityLabel("JPEG quality")
                }
            }
            TextField("Name", text: $model.exportName)
            LabeledContent("Folder") {
                Text(model.exportDirectory?.abbreviatedPath ?? "Not set")
                    .lineLimit(1).truncationMode(.head)
                    .foregroundStyle(model.exportDirectory == nil ? .secondary : .primary)
            }
            Button("Choose Folder…", systemImage: "folder") { model.presentImporter(.exportFolder) }
            Button("Export", systemImage: "square.and.arrow.up") { model.export() }
                .disabled(!model.canExport)
                .help(model.shownResult == nil ? "Stack a result first" : "Export the stacked image")
        }
    }
}

extension URL {
    var abbreviatedPath: String {
        (path as NSString).abbreviatingWithTildeInPath
    }
}
