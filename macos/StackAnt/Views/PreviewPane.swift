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
                Button("Open Folder…") { model.presentImporter(.folder) }
            }
        }
    }
}

/// Floating controls over the image: the only place glass is applied directly.
private struct PreviewOverlay: View {
    let model: AppModel

    var body: some View {
        GlassEffectContainer(spacing: 14) {
            VStack(spacing: 10) {
                if let activity = model.activity {
                    ActivityPill(activity: activity) { model.cancel() }
                } else if let status = model.status {
                    StatusPill(status: status, model: model)
                }
                if model.display != nil { ViewHUD(model: model) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .animation(.smooth, value: model.activity != nil)
        .animation(.smooth, value: model.status)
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
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(activity.title), \(Int((activity.progress?.fraction ?? 0) * 100)) percent")
    }
}

private struct StatusPill: View {
    let status: AppModel.Status
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: status.isError ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(status.isError ? Color.orange : Color.secondary)
            Text(status.text)
                .font(.callout)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if !status.revealURLs.isEmpty {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(status.revealURLs)
                }
                .buttonStyle(.borderless)
            }
            Button {
                model.dismissStatus(status.id)
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 640)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
        .task(id: status.id) {
            guard !status.isError else { return }
            try? await Task.sleep(for: .seconds(10))
            model.dismissStatus(status.id)
        }
    }
}

private struct ViewHUD: View {
    @Bindable var model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            if model.shownResult != nil {
                Picker("Show", selection: $model.showInputFrame) {
                    Text("Result").tag(false)
                    Text("Frame").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 130)
                .padding(5)
                .glassEffect(.regular, in: .capsule)
                .help("Switch between the stacked result and the selected input frame (V)")
            }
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
                .frame(width: 200)
                .padding(5)
                .glassEffect(.regular, in: .capsule)
                .help("Compare the results of both methods")
            }
            HStack(spacing: 6) {
                Button("Zoom Out", systemImage: "minus.magnifyingglass") { model.zoomOut() }
                    .disabled(model.zoom <= 1)
                Button("Fit", systemImage: "arrow.up.left.and.down.right.magnifyingglass") { model.zoomToFit() }
                Button("Actual Size", systemImage: "1.magnifyingglass") { model.zoomToActualSize() }
                Button("Zoom In", systemImage: "plus.magnifyingglass") { model.zoomIn() }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .controlSize(.regular)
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
                Image(decorative: display.image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: fit.width * model.zoom, height: fit.height * model.zoom)
                    .backgroundExtensionEffect()
                    .frame(minWidth: geo.size.width, minHeight: geo.size.height)
                    .onTapGesture(count: 2) {
                        model.zoom > 1.01 ? model.zoomToFit() : model.zoomToActualSize()
                    }
                    .gesture(panGesture)
                    .accessibilityLabel("Preview image")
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
