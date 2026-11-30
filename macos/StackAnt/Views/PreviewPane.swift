import AppKit
import StackAntCore
import SwiftUI

struct PreviewPane: View {
    @Bindable var model: AppModel

    var body: some View {
        ZStack {
            if let display = model.display {
                ZoomableImage(display: display, model: model)
            } else if model.stage == .empty {
                EmptyInputView(model: model)
            } else {
                ContentUnavailableView {
                    Label("No Preview Yet", systemImage: "photo")
                } description: {
                    Text(model.isBusy ? "Working…" : "Extract frames to start.")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) { PreviewOverlay(model: model) }
    }
}

private struct EmptyInputView: View {
    let model: AppModel

    var body: some View {
        ContentUnavailableView {
            Label("Open a Focus-Pull Video", systemImage: "film.stack")
        } description: {
            Text("Drop a video or a folder of frames here, or choose one to start.")
        } actions: {
            HStack {
                Button("Open Video…") { model.presentImporter(.video) }
                    .accessibilityIdentifier("preview.empty.openVideo")
                Button("Open Folder…") { model.presentImporter(.folder) }
                    .accessibilityIdentifier("preview.empty.openFolder")
            }
        }
    }
}

/// Floating controls over the image: the only place glass is applied directly. One container
/// so neighbouring shapes sample each other and morph as they appear and disappear.
private struct PreviewOverlay: View {
    let model: AppModel
    @Namespace private var glass

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            VStack(spacing: 12) {
                if let activity = model.activity {
                    ActivityPill(activity: activity) { model.cancel() }
                        .glassEffectID("message", in: glass)
                } else if let status = model.status {
                    StatusPill(status: status, model: model)
                        .glassEffectID("message", in: glass)
                }
                if model.display != nil { ViewHUD(model: model, glass: glass) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .animation(.smooth, value: model.activity != nil)
        .animation(.smooth, value: model.status)
        .animation(.smooth, value: model.shownResult != nil)
        .animation(.smooth, value: model.results.count)
    }
}

private struct ActivityPill: View {
    let activity: AppModel.Activity
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let progress = activity.progress {
                ProgressView(value: min(max(progress.fraction, 0), 1))
                    .progressViewStyle(.linear)
                    .frame(width: 140)
                VStack(alignment: .leading, spacing: 0) {
                    Text(activity.title).font(.callout.weight(.medium))
                    if !progress.label.isEmpty {
                        Text(progress.label).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                ProgressView().controlSize(.small)
                Text(activity.title).font(.callout.weight(.medium))
            }
            Button("Cancel", action: cancel)
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("preview.activity.cancel")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(activity.title), \(Int((activity.progress?.fraction ?? 0) * 100)) percent")
        .accessibilityIdentifier("preview.activity")
    }
}

private struct StatusPill: View {
    let status: AppModel.Status
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .foregroundStyle(status.isError ? Color.orange : status.revealURLs.isEmpty ? Color.secondary : Color.green)
                .imageScale(.large)
            Text(status.text)
                .font(.callout)
                .lineLimit(2)
                // Hug short messages; wrap long ones at a readable width instead of a wide capsule.
                .frame(maxWidth: 520, alignment: .leading)
                .fixedSize()
                .accessibilityIdentifier("preview.status.text")
            if !status.revealURLs.isEmpty {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(status.revealURLs)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .accessibilityIdentifier("preview.status.reveal")
            }
            Button("Dismiss", systemImage: "xmark") {
                model.dismissStatus(status.id)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss message")
            .accessibilityIdentifier("preview.status.dismiss")
        }
        .padding(.leading, 18)
        .padding(.trailing, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("preview.status")
        .task(id: status.id) {
            // An export banner keeps its Show in Finder action around longer than plain notes.
            guard !status.isError else { return }
            try? await Task.sleep(for: .seconds(status.revealURLs.isEmpty ? 10 : 20))
            model.dismissStatus(status.id)
        }
    }

    private var icon: String {
        if status.isError { return "exclamationmark.triangle.fill" }
        return status.revealURLs.isEmpty ? "info.circle" : "checkmark.circle.fill"
    }
}

/// View controls under the image: what to show (result/frame, which method) in one glass
/// group, zoom in another, so each cluster reads as one control.
private struct ViewHUD: View {
    @Bindable var model: AppModel
    let glass: Namespace.ID

    var body: some View {
        HStack(spacing: 20) {
            if model.shownResult != nil {
                HStack(spacing: 8) {
                    Picker("Show", selection: $model.showInputFrame) {
                        Text("Result").tag(false)
                        Text("Frame").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("Switch between the stacked result and the selected input frame (V)")
                    .accessibilityIdentifier("preview.resultFrameToggle")
                    if model.results.count > 1, !model.showsFrame {
                        Picker("Method", selection: Binding(
                            get: { model.shownMethod ?? .pyramid },
                            set: { model.showMethod($0) }
                        )) {
                            ForEach([StackMethod.pyramid, .focusStack], id: \.self) { method in
                                Text(method.title).tag(method)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .help("Compare the results of both methods")
                        .accessibilityIdentifier("preview.methodPicker")
                    }
                }
                .padding(6)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("view", in: glass)
            }
            HStack(spacing: 2) {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { model.zoomOut() }
                    .disabled(model.zoom <= 1)
                    .accessibilityIdentifier("preview.zoomOut")
                Button("Fit", systemImage: "arrow.up.left.and.down.right.magnifyingglass") { model.zoomToFit() }
                    .accessibilityIdentifier("preview.zoomFit")
                Button("Actual Size", systemImage: "1.magnifyingglass") { model.zoomToActualSize() }
                    .accessibilityIdentifier("preview.zoomActual")
                Button("Zoom In", systemImage: "plus.magnifyingglass") { model.zoomIn() }
                    .accessibilityIdentifier("preview.zoomIn")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .imageScale(.large)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: .capsule)
            .glassEffectID("zoom", in: glass)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Aspect-fit image in a ScrollView: trackpad scrolling pans, pinch and the HUD zoom,
/// a drag pans with the mouse, double-click toggles fit and actual size.
struct ZoomableImage: View {
    let display: AppModel.DisplayImage
    @Bindable var model: AppModel
    @Environment(\.displayScale) private var displayScale

    @State private var position = ScrollPosition()
    @State private var contentOffset = CGPoint.zero
    @State private var viewport = CGSize.zero
    @State private var pinchBase: Double?
    @State private var dragBase: CGPoint?

    var body: some View {
        GeometryReader { geo in
            let fit = Self.fitSize(of: display.image, in: geo.size)
            ScrollView([.horizontal, .vertical]) {
                Image(display.image, scale: 1, label: Text(model.previewDescription))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: fit.width * model.zoom, height: fit.height * model.zoom)
                    .backgroundExtensionEffect()
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    .onTapGesture(count: 2) {
                        model.zoom > 1.01 ? model.zoomToFit() : model.zoomToActualSize()
                    }
                    .gesture(panGesture)
                    .accessibilityIdentifier("preview.image")
            }
            .scrollPosition($position)
            .scrollIndicators(.automatic)
            .defaultScrollAnchor(.center)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .onScrollGeometryChange(for: CGPoint.self, of: { $0.contentOffset }) { _, new in
                contentOffset = new
            }
            .gesture(pinchGesture)
            .onChange(of: geo.size, initial: true) { _, size in
                viewport = size
                updateActualZoom(fit: Self.fitSize(of: display.image, in: size))
            }
            .onChange(of: display.id) {
                updateActualZoom(fit: Self.fitSize(of: display.image, in: geo.size))
            }
            .onChange(of: model.zoom) { old, new in
                recenter(from: old, to: new)
            }
        }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                guard model.zoom > 1 else { return }
                let base = dragBase ?? contentOffset
                dragBase = base
                position.scrollTo(
                    x: base.x - value.translation.width,
                    y: base.y - value.translation.height
                )
            }
            .onEnded { _ in dragBase = nil }
    }

    private var pinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let base = pinchBase ?? model.zoom
                pinchBase = base
                model.setZoom(base * value.magnification)
            }
            .onEnded { _ in pinchBase = nil }
    }

    private func updateActualZoom(fit: CGSize) {
        let full = model.fullPixelSize
        guard fit.width > 0, full.width > 0 else { return }
        model.actualSizeZoom = full.width / displayScale / fit.width
    }

    /// Keeps the viewport centre fixed while the content grows or shrinks.
    private func recenter(from old: Double, to new: Double) {
        guard old > 0, viewport.width > 0 else { return }
        let ratio = new / old
        let centreX = contentOffset.x + viewport.width / 2
        let centreY = contentOffset.y + viewport.height / 2
        position.scrollTo(x: centreX * ratio - viewport.width / 2, y: centreY * ratio - viewport.height / 2)
    }

    static func fitSize(of image: CGImage, in container: CGSize) -> CGSize {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard w > 0, h > 0, container.width > 0, container.height > 0 else { return .zero }
        let scale = min(container.width / w, container.height / h)
        return CGSize(width: w * scale, height: h * scale)
    }
}
